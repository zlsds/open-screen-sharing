package rfb

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"io"
	"math/rand/v2"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func benchmarkClipboard() *Clipboard {
	return &Clipboard{Items: []ClipboardItem{{Flavors: []ClipboardFlavor{
		{Type: TypeUTF8PlainText, Data: bytes.Repeat([]byte("Remote desktop clipboard — example text\n"), 24000)},
		{Type: typeUTF16PlainText, Data: bytes.Repeat([]byte{'a', 0, 'b', 0, 10, 0}, 160000)},
		{Type: "public.png", Tags: []ClipboardTag{{Key: "com.apple.ostype", Value: "PNGf"}}, Data: benchmarkBytes(512 << 10)},
	}}}}
}

func benchmarkBytes(size int) []byte {
	data := make([]byte, size)
	random := rand.NewChaCha8([32]byte{1})
	random.Read(data)
	return data
}

func BenchmarkPasteboard(b *testing.B) {
	for _, fixture := range []struct {
		name      string
		clipboard *Clipboard
	}{
		{"Text", NewTextClipboard(string(bytes.Repeat([]byte("Remote desktop clipboard — example text\n"), 24000)))},
		{"Mixed", benchmarkClipboard()},
	} {
		archive := buildPasteboardArchive(nil, fixture.clipboard, int(pasteboardArchiveSize(fixture.clipboard)))
		b.Run("Message/"+fixture.name, func(b *testing.B) {
			b.SetBytes(int64(len(archive)))
			for b.Loop() {
				if _, err := pasteboardMessage(fixture.clipboard, 1); err != nil {
					b.Fatal(err)
				}
			}
		})
		if fixture.name == "Mixed" {
			b.Run("Build", func(b *testing.B) {
				b.SetBytes(int64(len(archive)))
				for b.Loop() {
					_ = buildPasteboardArchive(nil, fixture.clipboard, int(pasteboardArchiveSize(fixture.clipboard)))
				}
			})
			b.Run("Parse", func(b *testing.B) {
				b.SetBytes(int64(len(archive)))
				for b.Loop() {
					if _, err := parsePasteboardArchive(archive); err != nil {
						b.Fatal(err)
					}
				}
			})
			message, err := pasteboardMessage(fixture.clipboard, 1)
			if err != nil {
				b.Fatal(err)
			}
			b.Run("Inflate", func(b *testing.B) {
				b.SetBytes(int64(len(archive)))
				for b.Loop() {
					if _, err := inflatePasteboard(message[16:], uint32(len(archive))); err != nil {
						b.Fatal(err)
					}
				}
			})
		}
	}
}

func BenchmarkReceiveRawRectangles(b *testing.B) {
	for _, fixture := range []struct {
		name                    string
		width, height, fw, cols int
	}{
		{"FullHD", 1920, 1080, 1920, 1},
		{"Clipped", 1920, 1080, 1792, 1},
		{"Tiles", 64, 64, 1024, 16},
	} {
		b.Run(fixture.name, func(b *testing.B) {
			payload := benchmarkBytes(fixture.width * fixture.height * 4)
			var wire []byte
			for tile := range fixture.cols {
				wire = binary.BigEndian.AppendUint16(wire, uint16(tile*fixture.width))
				wire = binary.BigEndian.AppendUint16(wire, 0)
				wire = binary.BigEndian.AppendUint16(wire, uint16(fixture.width))
				wire = binary.BigEndian.AppendUint16(wire, uint16(fixture.height))
				wire = binary.BigEndian.AppendUint32(wire, uint32(EncodingRaw))
				wire = append(wire, payload...)
			}
			r := bytes.NewReader(wire)
			source := bufio.NewReaderSize(r, 256<<10)
			client := Client{stream: &stream{source: source}, framebuffer: bgra.New(fixture.fw, fixture.height)}
			b.SetBytes(int64(len(payload) * fixture.cols))
			for b.Loop() {
				r.Reset(wire)
				source.Reset(r)
				if _, err := client.receiveRectangles(fixture.cols); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

func BenchmarkZRLE(b *testing.B) {
	const width, height = 640, 384
	for _, fixture := range []struct {
		name string
		tile []byte
	}{
		{"Raw", append([]byte{0}, benchmarkBytes(64*64*3)...)},
		{"Palette2", append([]byte{2, 0, 0, 0, 0xff, 0xff, 0xff}, benchmarkBytes(64*64/8)...)},
	} {
		b.Run(fixture.name, func(b *testing.B) {
			data := bytes.Repeat(fixture.tile, width*height/(64*64))
			framebuffer := bgra.New(width, height)
			var d decoders
			b.SetBytes(width * height * 4)
			for b.Loop() {
				if err := d.decodeZRLE(framebuffer, 0, 0, width, height, data); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

func BenchmarkApplePixels(b *testing.B) {
	const width, height = 1920, 1080
	for _, fixture := range []struct {
		name     string
		rowBytes int
		blit     func(*bgra.Image, []byte)
	}{
		{"Halftone", width / 8, func(fb *bgra.Image, data []byte) { blitHalftone(fb, 0, 0, width, height, data, width/8) }},
		{"Gray", width / 2, func(fb *bgra.Image, data []byte) { blitGray(fb, 0, 0, width, height, data, width/2) }},
		{"Thousands", width * 2, func(fb *bgra.Image, data []byte) { blitThousands(fb, 0, 0, width, height, data) }},
	} {
		b.Run(fixture.name, func(b *testing.B) {
			data := benchmarkBytes(fixture.rowBytes * height)
			framebuffer := bgra.New(width, height)
			b.SetBytes(width * height * 4)
			for b.Loop() {
				fixture.blit(framebuffer, data)
			}
		})
	}
}

func BenchmarkZlibRectangle(b *testing.B) {
	const size = 1920 * 1080 * 4
	var wire bytes.Buffer
	writer := zlib.NewWriter(&wire)
	data := bytes.Repeat(benchmarkBytes(4<<10), size/(4<<10))
	writer.Write(data)
	writer.Flush()
	first := bytes.Clone(wire.Bytes())
	wire.Reset()
	writer.Write(data)
	writer.Flush()
	next := wire.Bytes()
	var decoder zlibStream
	if _, err := decoder.inflate(first, len(data)); err != nil {
		b.Fatal(err)
	}
	b.SetBytes(int64(len(data)))
	for b.Loop() {
		if _, err := decoder.inflate(next, len(data)); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkAppleRecords(b *testing.B) {
	body := benchmarkBytes(recordMaximumBody)
	keys := recordKeys{key: [16]byte{1}, iv: [16]byte{2}}
	var encoder recordEncoder
	encoder.rekey(keys)
	encoded := make([]byte, 0, recordMaximumSize+2)
	input := bytes.NewReader(nil)
	source := bufio.NewReader(input)
	reader := &recordReader{source: source}
	reader.decoder.rekey(keys)
	out := make([]byte, len(body))
	messages := [][]byte{body}
	b.SetBytes(int64(len(body)))
	for b.Loop() {
		encoded = encoder.encode(encoded[:0], messages)
		input.Reset(encoded)
		source.Reset(input)
		if _, err := io.ReadFull(reader, out); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkRSAAESRecords(b *testing.B) {
	body := benchmarkBytes(rsaAESMessageSize)
	key := [16]byte{1}
	sealer, err := newEAX(key[:])
	if err != nil {
		b.Fatal(err)
	}
	opener, err := newEAX(key[:])
	if err != nil {
		b.Fatal(err)
	}
	encoder := rsaAESEncoder{out: sealer}
	encoded := make([]byte, 0, rsaAESMessageSize+18)
	input := bytes.NewReader(nil)
	reader := &rsaAESReader{source: input, in: opener}
	out := make([]byte, len(body))
	messages := [][]byte{body}
	b.SetBytes(int64(len(body)))
	for b.Loop() {
		encoded = encoder.encode(encoded[:0], messages)
		input.Reset(encoded)
		if _, err := io.ReadFull(reader, out); err != nil {
			b.Fatal(err)
		}
	}
}
