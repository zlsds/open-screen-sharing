package rfb

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"context"
	"crypto/aes"
	"encoding/binary"
	"errors"
	"io"
	"log/slog"
	"math"
	"net"
	"slices"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
)

func TestPasteboardWireRoundTrip(t *testing.T) {
	utf16Data := []byte{0x11, 0x12, 0x21, 0x22, 0x31, 0x32, 0x41, 0x42, 0x51, 0x52}
	clipboard := &Clipboard{
		Promise: true,
		Items: []ClipboardItem{{Flavors: []ClipboardFlavor{
			{Type: typeUTF16PlainText, Data: utf16Data, Tags: []ClipboardTag{{Key: "encoding", Value: "native"}}},
			{Type: typeUTF16PlainText, Data: []byte{0x51, 0x52, 0x53}},
			{Type: "public.png", Promise: true},
		}}},
	}
	message, err := pasteboardMessage(clipboard, 19)
	if err != nil {
		t.Fatal(err)
	}
	original := bytes.Clone(message)
	for index := range 3 {
		if _, err := pasteboardMessage(NewTextClipboard(string(rune('a'+index))), 0); err != nil {
			t.Fatal(err)
		}
	}
	if !bytes.Equal(original, message) {
		t.Fatal("a subsequent message modified a previously returned buffer")
	}
	if message[0] != 0x1f || message[2] != 1 || binary.BigEndian.Uint32(message[4:]) != 19 ||
		int(binary.BigEndian.Uint32(message[12:])) != len(message)-16 {
		t.Fatalf("unexpected message header %x", message[:16])
	}
	archive, err := inflatePasteboard(message[16:], binary.BigEndian.Uint32(message[8:]))
	if err != nil {
		t.Fatal(err)
	}
	var networkOrder []byte
	for pair := range len(utf16Data) / 2 {
		word := binary.NativeEndian.Uint16(utf16Data[pair*2:])
		networkOrder = binary.BigEndian.AppendUint16(networkOrder, word)
	}
	if !bytes.Contains(archive, networkOrder) {
		t.Fatal("archive is missing the UTF-16BE data")
	}
	parsed, err := parsePasteboardArchive(archive)
	if err != nil {
		t.Fatal(err)
	}
	clear(archive)
	items := parsed.Items
	if len(items) != 1 || len(items[0].Flavors) != 3 {
		t.Fatalf("decoded unexpected items: %+v", items)
	}
	for index, want := range clipboard.Items[0].Flavors {
		got := items[0].Flavors[index]
		if got.Type != want.Type || got.Promise != want.Promise || !bytes.Equal(got.Data, want.Data) || !slices.Equal(got.Tags, want.Tags) {
			t.Fatalf("decoded flavor %d: got %+v, want %+v", index, got, want)
		}
	}
	if _, err := parsePasteboardArchive([]byte{0xff, 0xff, 0xff, 0xff}); err == nil {
		t.Fatal("accepted an oversized flavor count")
	}
}

func TestPasteboardCompressionFallbackAndReaderReuse(t *testing.T) {
	clipboard := NewTextClipboard(string(bytes.Repeat([]byte("a short repeated sentence.\n"), 30000)))
	size := int(pasteboardArchiveSize(clipboard))
	message, fastSize, err := appendCompressedPasteboard(nil, clipboard, size, math.MaxInt)
	if err != nil {
		t.Fatal(err)
	}
	if message[1]>>6 != 0 {
		t.Fatalf("unexpected zlib header: %x", message[:2])
	}
	limited, compressedSize, err := appendCompressedPasteboard(nil, clipboard, size, fastSize-1)
	if err != nil {
		t.Fatal(err)
	}
	if compressedSize >= fastSize || len(limited) != compressedSize || limited[1]>>6 != 3 {
		t.Fatalf("expected a smaller, higher-compression payload, got %d bytes after %d bytes", compressedSize, fastSize)
	}
	want := buildPasteboardArchive(nil, clipboard, size)
	var complete bytes.Buffer
	writer := zlib.NewWriter(&complete)
	if _, err = writer.Write(want); err != nil {
		t.Fatal(err)
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	corrupt := bytes.Clone(complete.Bytes())
	corrupt[len(corrupt)-1] ^= 0xff
	if _, err = inflatePasteboard(corrupt, uint32(size)); !errors.Is(err, zlib.ErrChecksum) {
		t.Fatalf("invalid checksum: got %v", err)
	}
	if got, err := inflatePasteboard(limited, uint32(size)); err != nil || !bytes.Equal(got, want) {
		t.Fatalf("sync-flushed stream after invalid checksum: got %d bytes, err %v", len(got), err)
	}
	if _, err = inflatePasteboard(complete.Bytes(), uint32(size)+1); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("declared an extra byte: got %v", err)
	}
}

func TestReceiveRawRectanglesClipping(t *testing.T) {
	pixelA := []byte{1, 2, 3, 0}
	pixelB := []byte{4, 5, 6, 0}
	var wire []byte
	addRect := func(x, y, width, height uint16, pixel []byte) {
		wire = binary.BigEndian.AppendUint16(wire, x)
		wire = binary.BigEndian.AppendUint16(wire, y)
		wire = binary.BigEndian.AppendUint16(wire, width)
		wire = binary.BigEndian.AppendUint16(wire, height)
		wire = binary.BigEndian.AppendUint32(wire, uint32(EncodingRaw))
		wire = append(wire, bytes.Repeat(pixel, int(width)*int(height))...)
	}
	addRect(1, 1, 4, 4, pixelA)
	addRect(5, 1, 2, 2, pixelA)
	addRect(0, 0, 1, 1, pixelB)
	source := bufio.NewReader(bytes.NewReader(wire))
	framebuffer := &bgra.Image{Width: 3, Height: 3, Stride: 16, Pix: make([]byte, 3*16)}
	client := Client{stream: &stream{raw: source, source: source}, framebuffer: framebuffer}
	update, err := client.receiveRectangles(3)
	if err != nil {
		t.Fatal(err)
	}
	if update.Dirty != (Rectangle{Width: 3, Height: 3}) ||
		update.Largest != (Rectangle{X: 1, Y: 1, Width: 2, Height: 2, Encoding: EncodingRaw}) {
		t.Fatalf("unexpected update %+v", update)
	}
	var want [48]byte
	copy(want[:], []byte{4, 5, 6, 0xff})
	for _, offset := range []int{20, 24, 36, 40} {
		copy(want[offset:], []byte{1, 2, 3, 0xff})
	}
	if !bytes.Equal(framebuffer.Pix, want[:]) {
		t.Fatalf("framebuffer contents or padding changed incorrectly: %x", framebuffer.Pix)
	}
	if _, err = source.ReadByte(); err != io.EOF {
		t.Fatalf("unconsumed raw payload, err = %v", err)
	}
}

func TestApplePixelConversionClipping(t *testing.T) {
	const width, height = 11, 3
	for _, fixture := range []struct {
		name     string
		rowBytes int
		blit     func(*bgra.Image, []byte)
		pixel    func([]byte, int) uint32
	}{
		{"Halftone", 2, func(fb *bgra.Image, data []byte) { blitHalftone(fb, -3, -1, width, height, data, 2) }, func(row []byte, x int) uint32 {
			return 0xff000000 | uint32(row[x/8]>>(7-x%8)&1)*0xffffff
		}},
		{"Gray", 6, func(fb *bgra.Image, data []byte) { blitGray(fb, -3, -1, width, height, data, 6) }, func(row []byte, x int) uint32 {
			nibble := row[x/2] >> (4 * (1 - x%2)) & 15
			value := uint32(nibble) * 16
			if nibble == 15 {
				value = 255
			}
			return 0xff000000 | value*0x010101
		}},
		{"Thousands", 22, func(fb *bgra.Image, data []byte) { blitThousands(fb, -3, -1, width, height, data) }, func(row []byte, x int) uint32 {
			wire := uint32(binary.BigEndian.Uint16(row[x*2:]))
			expand := func(value uint32) uint32 { return value<<3 | value>>2 }
			return 0xff000000 | expand(wire>>10&31)<<16 | expand(wire>>5&31)<<8 | expand(wire&31)
		}},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			data := benchmarkBytes(fixture.rowBytes * height)
			framebuffer := &bgra.Image{Width: 7, Height: 3, Stride: 32, Pix: make([]byte, 96)}
			fixture.blit(framebuffer, data)
			for y := range 3 {
				for x := range 8 {
					var want uint32
					if x < 7 && y < 2 {
						want = fixture.pixel(data[(y+1)*fixture.rowBytes:], x+3)
					}
					if got := binary.LittleEndian.Uint32(framebuffer.Pix[y*framebuffer.Stride+x*4:]); got != want {
						t.Fatalf("pixel (%d,%d) = %08x, want %08x", x, y, got, want)
					}
				}
			}
		})
	}
}

func TestZRLEPackedRowsAndRawBounds(t *testing.T) {
	const width, height = 5, 2
	packed := []byte{2, 0, 0, 0, 1, 2, 3, 0xaf, 0x57}
	fb := bgra.New(width, height)
	var d decoders
	if err := d.decodeZRLE(fb, 0, 0, width, height, packed); err != nil {
		t.Fatal(err)
	}
	for y := range height {
		for x := range width {
			want := uint32(0xff000000)
			if packed[7+y]>>(7-x)&1 != 0 {
				want = 0xff030201
			}
			if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(x, y):]); got != want {
				t.Fatalf("pixel (%d,%d) = %08x, want %08x", x, y, got, want)
			}
		}
	}
	raw := append([]byte{0}, make([]byte, width*height*3-1)...)
	if err := d.decodeZRLE(fb, 0, 0, width, height, raw); err == nil {
		t.Fatal("accepted raw ZRLE data ending inside a tile")
	}
}

func TestEAXPublishedVector(t *testing.T) {
	key := [16]byte{0x23, 0x39, 0x52, 0xde, 0xe4, 0xd5, 0xed, 0x5f, 0x9b, 0x9c, 0x6d, 0x6f, 0xf8, 0x0f, 0xf4, 0x78}
	nonce := [16]byte{0x62, 0xec, 0x67, 0xf9, 0xc3, 0xa4, 0xa4, 0x07, 0xfc, 0xb2, 0xa8, 0xc4, 0x90, 0x31, 0xa8, 0xb3}
	header := [8]byte{0x6b, 0xfb, 0x91, 0x4f, 0xd0, 0x7e, 0xae, 0x6b}
	want := [16]byte{0xe0, 0x37, 0x83, 0x0e, 0x83, 0x89, 0xf2, 0x7b, 0x02, 0x5a, 0x2d, 0x65, 0x27, 0xe7, 0x9d, 0x01}
	mode, err := newEAX(key[:])
	if err != nil {
		t.Fatal(err)
	}
	if got := mode.seal(nil, nonce[:], nil, header[:]); !bytes.Equal(got, want[:]) {
		t.Fatalf("EAX tag = %x, want %x", got, want)
	}
	if _, err := mode.open(nil, nonce[:], want[:], header[:]); err != nil {
		t.Fatal(err)
	}
	want[0] ^= 1
	if _, err := mode.open(nil, nonce[:], want[:], header[:]); !errors.Is(err, errRSAAESMessage) {
		t.Fatalf("invalid authentication tag: got %v", err)
	}
}

func TestZlibRectangleHistoryAndLimit(t *testing.T) {
	body := benchmarkBytes(32 << 10)
	var compressed bytes.Buffer
	writer := zlib.NewWriter(&compressed)
	writeBlock := func() []byte {
		t.Helper()
		compressed.Reset()
		if _, err := writer.Write(body); err != nil {
			t.Fatal(err)
		}
		if err := writer.Flush(); err != nil {
			t.Fatal(err)
		}
		return bytes.Clone(compressed.Bytes())
	}
	first, second := writeBlock(), writeBlock()
	var decoder zlibStream
	for i, block := range [][]byte{first, second} {
		got, err := decoder.inflate(block, len(body))
		if err != nil || !bytes.Equal(got, body) {
			t.Fatalf("rectangle %d: %d decoded bytes, err %v", i, len(got), err)
		}
	}
	var limited zlibStream
	if _, err := limited.inflate(first, len(body)-1); err == nil {
		t.Fatal("decoded rectangle beyond its inflated length limit")
	}
}

func TestAppleRecordsReuseCiphertextBuffer(t *testing.T) {
	keys := recordKeys{key: [16]byte{9}, iv: [16]byte{8}}
	var encoder recordEncoder
	if err := encoder.rekey(keys); err != nil {
		t.Fatal(err)
	}
	input := bytes.NewReader(nil)
	source := bufio.NewReader(input)
	decoder := &recordReader{source: source}
	if err := decoder.decoder.rekey(keys); err != nil {
		t.Fatal(err)
	}
	var wire []byte
	for _, messages := range [][][]byte{
		{benchmarkBytes(recordMaximumBody + 27)},
		{[]byte("one"), []byte(" and two")},
		{[]byte("one-byte padding test")},
		{benchmarkBytes(recordMaximumBody), []byte("spillover")},
	} {
		want := bytes.Join(messages, nil)
		wire = encoder.encode(wire[:0], messages)
		input.Reset(wire)
		source.Reset(input)
		buf, err := io.ReadAll(decoder)
		if err != nil || !bytes.Equal(buf, want) {
			t.Fatalf("decoded %d/%d bytes, err %v", len(buf), len(want), err)
		}
	}
}

func TestMediaStreamAutoUpdateImmediateCursor(t *testing.T) {
	var commands [16]byte
	commands[0x09/8] |= 0x80 >> (0x09 % 8)
	client := Client{
		info:        ServerInfo{Extended: true, Commands: commands},
		mediaStream: true,
		pushing:     true,
	}
	messages := client.updateRequests(1920, 1080)
	if len(messages) != 2 {
		t.Fatalf("updateRequests len = %d, want 2", len(messages))
	}
	if got := messages[0]; len(got) != 10 || got[0] != 3 || binary.BigEndian.Uint16(got[6:]) != 1 || binary.BigEndian.Uint16(got[8:]) != 1 {
		t.Fatalf("initial FBUR = %x, want 1x1 non-incremental", got)
	}
	auto := messages[1]
	if len(auto) != 16 || auto[0] != 0x09 {
		t.Fatalf("auto update message = %x, want 16-byte 0x09", auto)
	}
	if interval := binary.BigEndian.Uint32(auto[4:]); interval != 0 {
		t.Fatalf("mediaStream AutoFrameBufferUpdate interval = %d us, want 0 (unpaced cursor updates)", interval)
	}
	if w, h := binary.BigEndian.Uint16(auto[12:]), binary.BigEndian.Uint16(auto[14:]); w != 1 || h != 1 {
		t.Fatalf("mediaStream AutoFrameBufferUpdate rect = %dx%d, want 1x1", w, h)
	}

	// Standard mode still uses configured updateInterval and full framebuffer size.
	client.mediaStream = false
	client.updateInterval = 16 * time.Millisecond
	stdMessages := client.updateRequests(1920, 1080)
	if len(stdMessages) != 2 {
		t.Fatalf("standard updateRequests len = %d, want 2", len(stdMessages))
	}
	if interval := binary.BigEndian.Uint32(stdMessages[1][4:]); interval != 16000 {
		t.Fatalf("standard AutoFrameBufferUpdate interval = %d us, want 16000", interval)
	}
	if w, h := binary.BigEndian.Uint16(stdMessages[1][12:]), binary.BigEndian.Uint16(stdMessages[1][14:]); w != 1920 || h != 1080 {
		t.Fatalf("standard AutoFrameBufferUpdate rect = %dx%d, want 1920x1080", w, h)
	}
}

func TestFileTransferOnlySuppressesFramebufferUpdates(t *testing.T) {
	var commands [16]byte
	commands[0x09/8] |= 0x80 >> (0x09 % 8)

	clientConn, serverConn := net.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	var received bytes.Buffer
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		_, _ = io.Copy(&received, serverConn)
	}()

	client := &Client{
		logger:     slog.New(slog.DiscardHandler),
		options:    Options{FileTransferOnly: true, AutomaticUpdates: true},
		info:       ServerInfo{Width: 1920, Height: 1080, Dialect: DialectApple, Extended: true, Commands: commands},
		width:      1920,
		height:     1080,
		pushing:    true,
		conn:       clientConn,
		outbox:     box,
		writer:     writer,
		writerDone: writerDone,
		ctx:        ctx,
		cancel:     cancel,
		running:    true,
	}
	client.size.Store(uint64(1920)<<32 | 1080)

	if msgs := client.updateRequests(1920, 1080); len(msgs) != 0 {
		t.Fatalf("FileTransferOnly updateRequests len = %d, want 0", len(msgs))
	}
	if err := client.rearm(1920, 1080); err != nil {
		t.Fatalf("rearm: %v", err)
	}
	if err := client.SetMediaStream(false); err != nil {
		t.Fatalf("SetMediaStream(false): %v", err)
	}
	if err := client.SetDownloading(true); err != nil {
		t.Fatalf("SetDownloading(true): %v", err)
	}
	if err := client.startStandard(); err != nil {
		t.Fatalf("startStandard: %v", err)
	}
	if err := client.CloseWith(nil); err != nil {
		t.Fatalf("CloseWith: %v", err)
	}
	<-readerDone

	wire := received.Bytes()
	var msgTypes []byte
	for offset := 0; offset < len(wire); {
		msgType := wire[offset]
		msgTypes = append(msgTypes, msgType)
		switch msgType {
		case 0: // SetPixelFormat (20 bytes)
			if len(wire)-offset < 20 {
				t.Fatalf("truncated SetPixelFormat at offset %d", offset)
			}
			offset += 20
		case 2: // SetEncodings (4 + 4*count bytes)
			if len(wire)-offset < 4 {
				t.Fatalf("truncated SetEncodings header at offset %d", offset)
			}
			count := int(binary.BigEndian.Uint16(wire[offset+2:]))
			size := 4 + count*4
			if len(wire)-offset < size {
				t.Fatalf("truncated SetEncodings body at offset %d", offset)
			}
			offset += size
		default:
			t.Fatalf("unexpected message type 0x%x sent in FileTransferOnly mode (all bytes: %x)", msgType, wire)
		}
	}
	if !bytes.Equal(msgTypes, []byte{0, 2}) {
		t.Fatalf("FileTransferOnly sent message types %v, want [0 2] (only startStandard SetPixelFormat + SetEncodings)", msgTypes)
	}
}

func TestInputMessageBuildersAndCachedECB(t *testing.T) {
	if got := pointerEventMessage(ButtonLeft, 300, 400); !bytes.Equal(got, []byte{5, 1, 1, 0x2c, 1, 0x90}) {
		t.Fatalf("pointerEventMessage = %x", got)
	}
	if got := keyEventMessage(true, 0x0061); !bytes.Equal(got, []byte{4, 1, 0, 0, 0, 0, 0, 0x61}) {
		t.Fatalf("keyEventMessage = %x", got)
	}
	scroll := scrollWheelMessage(100, 200, 10, -20, scrollEvent{phase: PhaseChanged, momentum: 2, continuous: true})
	if len(scroll) != scrollWheelMessageSize || scroll[0] != 0x17 || binary.BigEndian.Uint16(scroll[2:]) != 54 || binary.BigEndian.Uint16(scroll[6:]) != eventScrollWheel {
		t.Fatalf("scrollWheelMessage header = %x (len %d)", scroll[:8], len(scroll))
	}
	if x, y := binary.BigEndian.Uint16(scroll[54:]), binary.BigEndian.Uint16(scroll[56:]); x != 100 || y != 200 {
		t.Fatalf("scrollWheelMessage pos = (%d,%d), want (100,200)", x, y)
	}
	gScroll := gestureScrollMessage(1.5, -2.5, PhaseChanged, 100, 200)
	if len(gScroll) != gestureScrollMessageSize || gScroll[0] != 0x17 || binary.BigEndian.Uint16(gScroll[2:]) != 32 || binary.BigEndian.Uint16(gScroll[6:]) != eventGestureScroll {
		t.Fatalf("gestureScrollMessage header = %x (len %d)", gScroll[:8], len(gScroll))
	}
	if x, y := binary.BigEndian.Uint16(gScroll[32:]), binary.BigEndian.Uint16(gScroll[34:]); x != 100 || y != 200 {
		t.Fatalf("gestureScrollMessage pos = (%d,%d), want (100,200)", x, y)
	}
	touchMsg := hidDigitizerMessage(7, []*touchContact{{id: 1, identity: 3, x: 1000, y: 2000}})
	if len(touchMsg) != 20+digitizerReportSize || touchMsg[0] != messageHIDReport || binary.LittleEndian.Uint32(touchMsg[14:]) != 7 || touchMsg[20] != digitizerReportID || touchMsg[21] != 1 {
		t.Fatalf("hidDigitizerMessage = %x", touchMsg[:24])
	}

	key := [16]byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	block, err := aes.NewCipher(key[:])
	if err != nil {
		t.Fatal(err)
	}
	ptrUncached, err := encryptedPointerMessage(key, ButtonLeft, 2, 512, 384)
	if err != nil {
		t.Fatal(err)
	}
	ptrCached, err := encryptedPointerMessageWithBlock(block, key, ButtonLeft, 2, 512, 384)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(ptrUncached, ptrCached) {
		t.Fatalf("cached pointer ECB mismatch: %x != %x", ptrCached, ptrUncached)
	}
	keyUncached, err := encryptedKeyMessage(key, keyFlagKeyCodeValid, 'a', true, KeyboardANSI, 0)
	if err != nil {
		t.Fatal(err)
	}
	keyCached, err := encryptedKeyMessageWithBlock(block, key, keyFlagKeyCodeValid, 'a', true, KeyboardANSI, 0)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(keyUncached, keyCached) {
		t.Fatalf("cached key ECB mismatch: %x != %x", keyCached, keyUncached)
	}
}

func TestMidSessionRekeyPreservesSequenceAndPlaintext(t *testing.T) {
	keys1 := recordKeys{key: [16]byte{1, 2, 3, 4}, iv: [16]byte{5, 6, 7, 8}}
	keys2 := recordKeys{key: [16]byte{9, 10, 11, 12}, iv: [16]byte{13, 14, 15, 16}}

	wrapBlock, err := aes.NewCipher(keys1.key[:])
	if err != nil {
		t.Fatal(err)
	}
	var rekeyBody [rekeySize]byte
	binary.BigEndian.PutUint32(rekeyBody[0:4], 2)
	wrapBlock.Encrypt(rekeyBody[4:20], keys2.key[:])
	wrapBlock.Encrypt(rekeyBody[20:36], keys2.iv[:])

	trailing := []byte("after-rekey")
	postRekey := []byte("post-rekey-payload")

	// Server record #0 under keys1 contains rekeyBody followed immediately by trailing plaintext.
	var serverEnc recordEncoder
	if err := serverEnc.rekey(keys1); err != nil {
		t.Fatal(err)
	}
	wire := serverEnc.encode(nil, [][]byte{rekeyBody[:], trailing})
	// Server record #1 under keys2 continues at sequence 1 (not reset to 0).
	if err := serverEnc.rekey(keys2); err != nil {
		t.Fatal(err)
	}
	wire = serverEnc.encode(wire, [][]byte{postRekey})
	if serverEnc.sequence != 2 {
		t.Fatalf("serverEnc.sequence = %d, want 2", serverEnc.sequence)
	}

	// Client stream starts with keys1 and recordEncoder already at sequence 1.
	clientEnc := &recordEncoder{}
	if err := clientEnc.rekey(keys1); err != nil {
		t.Fatal(err)
	}
	_ = clientEnc.encode(nil, [][]byte{[]byte("warmup")})
	if clientEnc.sequence != 1 {
		t.Fatalf("clientEnc.sequence before rekey = %d, want 1", clientEnc.sequence)
	}

	s := &stream{raw: bufio.NewReader(bytes.NewReader(wire))}
	s.source = s.raw
	if err := s.startRecords(keys1); err != nil {
		t.Fatal(err)
	}
	initialReader, ok := s.source.(*recordReader)
	if !ok {
		t.Fatal("expected *recordReader after initial startRecords")
	}

	client := &Client{
		logger:        slog.New(slog.DiscardHandler),
		stream:        s,
		recordEncoder: clientEnc,
		rekeyKeys:     keys1,
		pendingRekey:  false,
	}
	client.setWrapKey(keys1.key[:])

	if err := client.receiveRekey(); err != nil {
		t.Fatalf("receiveRekey: %v", err)
	}
	if client.stream.source != initialReader {
		t.Fatal("mid-session rekey replaced *recordReader instead of rekeying in place")
	}
	if initialReader.decoder.sequence != 1 {
		t.Fatalf("decoder sequence after rekey = %d, want 1", initialReader.decoder.sequence)
	}
	if client.recordEncoder.sequence != 1 {
		t.Fatalf("encoder sequence after rekey = %d, want 1", client.recordEncoder.sequence)
	}

	// Trailing plaintext from record #0 must still be intact.
	gotTrailing, err := client.stream.bytes(len(trailing))
	if err != nil {
		t.Fatalf("read trailing plaintext: %v", err)
	}
	if !bytes.Equal(gotTrailing, trailing) {
		t.Fatalf("trailing plaintext = %q, want %q", gotTrailing, trailing)
	}

	// Record #1 must decrypt under keys2 with sequence 1.
	gotPost, err := client.stream.bytes(len(postRekey))
	if err != nil {
		t.Fatalf("read post-rekey record: %v", err)
	}
	if !bytes.Equal(gotPost, postRekey) {
		t.Fatalf("post-rekey payload = %q, want %q", gotPost, postRekey)
	}
	if initialReader.decoder.sequence != 2 {
		t.Fatalf("decoder sequence after post-rekey record = %d, want 2", initialReader.decoder.sequence)
	}

	// Client outbound record must encrypt under keys2 with sequence 1.
	clientMsg := []byte("client-after-rekey")
	clientWire := client.encodeRecord(nil, [][]byte{clientMsg})
	if client.recordEncoder.sequence != 2 {
		t.Fatalf("encoder sequence after send = %d, want 2", client.recordEncoder.sequence)
	}
	serverReader := &recordReader{source: bufio.NewReader(bytes.NewReader(clientWire))}
	if err := serverReader.decoder.rekey(keys2); err != nil {
		t.Fatal(err)
	}
	serverReader.decoder.sequence = 1
	gotClientMsg, err := io.ReadAll(serverReader)
	if err != nil || !bytes.Equal(gotClientMsg, clientMsg) {
		t.Fatalf("server decode of client post-rekey record: got %q err=%v, want %q", gotClientMsg, err, clientMsg)
	}
}
