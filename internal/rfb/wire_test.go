package rfb

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"slices"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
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
