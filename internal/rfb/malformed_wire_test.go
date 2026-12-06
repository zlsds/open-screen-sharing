package rfb

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestMalformedWireMessagesRejectedSafely(t *testing.T) {
	t.Run("selectSession rejects length < 13 without panicking", func(t *testing.T) {
		for _, length := range []uint16{0, 1, 2, 12} {
			var wire [4]byte
			binary.BigEndian.PutUint16(wire[:2], length)
			client := &Client{stream: &stream{source: bufio.NewReader(bytes.NewReader(wire[:]))}}
			if err := client.selectSession(); err == nil {
				t.Fatalf("selectSession(length=%d) succeeded, want error", length)
			}
		}
	})

	t.Run("receiveRichCursor enforces maximumCursorSize", func(t *testing.T) {
		client := &Client{stream: &stream{source: bufio.NewReader(bytes.NewReader(nil))}}
		err := client.receiveRichCursor(Rectangle{Width: maximumCursorSize + 1, Height: 16})
		if err == nil {
			t.Fatal("receiveRichCursor over maximumCursorSize succeeded, want error")
		}
		err = client.receiveRichCursor(Rectangle{Width: 16, Height: maximumCursorSize + 1})
		if err == nil {
			t.Fatal("receiveRichCursor height over maximumCursorSize succeeded, want error")
		}
	})

	t.Run("decode rejects inflated size over limit and trims oversized buffers", func(t *testing.T) {
		var d decoders
		fb := bgra.New(16, 16)
		var wire []byte
		wire = binary.BigEndian.AppendUint32(wire, 0)
		// 16384 * 16384 * 4 = 1 GiB > maximumInflatedRectangle (512 MiB)
		err := d.decode(&stream{source: bufio.NewReader(bytes.NewReader(wire))}, fb, Rectangle{
			Width:    16384,
			Height:   16384,
			Encoding: EncodingZlib,
		})
		if err == nil {
			t.Fatal("decode huge zlib rectangle succeeded, want error")
		}

		// Oversized payload & output buffers (> 4 MiB) are trimmed after decode.
		const w, h = 1024, 1100 // 1024 * 1100 * 4 = ~4.5 MiB > 4 MiB
		raw := make([]byte, w*h*4)
		var comp bytes.Buffer
		zw := zlib.NewWriter(&comp)
		_, _ = zw.Write(raw)
		_ = zw.Flush()

		d.payload = make([]byte, 0, maximumRetainedBuffer+1024)
		var frame []byte
		frame = binary.BigEndian.AppendUint32(frame, uint32(comp.Len()))
		frame = append(frame, comp.Bytes()...)
		if err := d.decode(&stream{source: bufio.NewReader(bytes.NewReader(frame))}, fb, Rectangle{
			Width:    w,
			Height:   h,
			Encoding: EncodingZlib,
		}); err != nil {
			t.Fatalf("decode oversized valid zlib rect failed: %v", err)
		}
		if cap(d.payload) > maximumRetainedBuffer {
			t.Fatalf("d.payload cap = %d after decode, want trimmed", cap(d.payload))
		}
		if cap(d.zlib.output) > maximumRetainedBuffer {
			t.Fatalf("d.zlib.output cap = %d after decode, want trimmed", cap(d.zlib.output))
		}
		if d.zlib.input.Size() != 0 {
			t.Fatalf("d.zlib.input retained compressed slice (size=%d), want 0 after Reset(nil)", d.zlib.input.Size())
		}
	})

	t.Run("1080p zlib frames reuse output buffer without thrashing and trim truly oversized spikes", func(t *testing.T) {
		var d decoders
		const w, h = 1920, 1080
		fb := bgra.New(w, h)
		raw := make([]byte, w*h*4)

		var comp bytes.Buffer
		zw := zlib.NewWriter(&comp)
		encodeFrame := func() []byte {
			comp.Reset()
			_, _ = zw.Write(raw)
			_ = zw.Flush()
			var frame []byte
			frame = binary.BigEndian.AppendUint32(frame, uint32(comp.Len()))
			return append(frame, comp.Bytes()...)
		}

		// Frame 1 allocates the 1080p (~7.9 MiB) output buffer; must be retained.
		frame1 := encodeFrame()
		if err := d.decode(&stream{source: bufio.NewReader(bytes.NewReader(frame1))}, fb, Rectangle{
			Width:    w,
			Height:   h,
			Encoding: EncodingZlib,
		}); err != nil {
			t.Fatalf("decode 1080p frame 1 failed: %v", err)
		}
		if cap(d.zlib.output) < w*h*4 {
			t.Fatalf("1080p output buffer was trimmed: cap=%d, want >= %d", cap(d.zlib.output), w*h*4)
		}
		if d.zlib.input.Size() != 0 {
			t.Fatalf("d.zlib.input retained payload after frame 1: size=%d", d.zlib.input.Size())
		}
		ptrBefore := &d.zlib.output[0]

		// Frame 2 must reuse the exact same backing array without reallocating.
		frame2 := encodeFrame()
		if err := d.decode(&stream{source: bufio.NewReader(bytes.NewReader(frame2))}, fb, Rectangle{
			Width:    w,
			Height:   h,
			Encoding: EncodingZlib,
		}); err != nil {
			t.Fatalf("decode 1080p frame 2 failed: %v", err)
		}
		if &d.zlib.output[0] != ptrBefore {
			t.Fatal("1080p zlib output buffer reallocated instead of being reused")
		}

		// Truly oversized spike (> 1080p retention cap) must still be trimmed.
		retain1080p := retainedBufferSize(w, h)
		d.payload = make([]byte, 0, retain1080p+1<<20)
		d.zlib.output = make([]byte, 0, retain1080p+1<<20)
		frame3 := encodeFrame()
		if err := d.decode(&stream{source: bufio.NewReader(bytes.NewReader(frame3))}, fb, Rectangle{
			Width:    w,
			Height:   h,
			Encoding: EncodingZlib,
		}); err != nil {
			t.Fatalf("decode 1080p frame 3 failed: %v", err)
		}
		if cap(d.payload) > retain1080p {
			t.Fatalf("oversized d.payload cap = %d after decode, want <= %d", cap(d.payload), retain1080p)
		}
		if cap(d.zlib.output) > retain1080p {
			t.Fatalf("oversized d.zlib.output cap = %d after decode, want <= %d", cap(d.zlib.output), retain1080p)
		}

		// Resizing down to a small framebuffer trims the retained 1080p buffer.
		d.zlib.output = make([]byte, 0, w*h*4)
		d.resetMVS(640, 480)
		if cap(d.zlib.output) > maximumRetainedBuffer {
			t.Fatalf("after downsizing to 640x480, d.zlib.output cap = %d, want <= %d", cap(d.zlib.output), maximumRetainedBuffer)
		}
	})

	t.Run("receiveCutText handles math.MinInt32 safely", func(t *testing.T) {
		var header [7]byte
		binary.BigEndian.PutUint32(header[3:], 0x80000000)
		client := &Client{stream: &stream{source: bufio.NewReader(bytes.NewReader(header[:]))}}
		if err := client.receiveCutText(); err == nil {
			t.Fatal("receiveCutText(MinInt32) succeeded, want error")
		}

		// Small negative extended cut text within limit discards cleanly.
		var valid bytes.Buffer
		binary.BigEndian.PutUint32(header[3:], ^uint32(8)+1)
		valid.Write(header[:])
		valid.Write(make([]byte, 8))
		client2 := &Client{stream: &stream{source: bufio.NewReader(&valid)}}
		if err := client2.receiveCutText(); err != nil {
			t.Fatalf("receiveCutText(-8) failed: %v", err)
		}
	})

	t.Run("readSizedMessage uses unsigned comparison", func(t *testing.T) {
		var wire [4]byte
		binary.BigEndian.PutUint32(wire[:], 0xFFFFFFFF)
		h := &handshake{stream: &stream{source: bufio.NewReader(bytes.NewReader(wire[:]))}}
		if _, err := readSizedMessage(h, 1<<16); err == nil {
			t.Fatal("readSizedMessage(0xFFFFFFFF) succeeded, want error")
		}
	})

	t.Run("1080p ZRLE output buffer steps cleanly to retention cap without thrashing", func(t *testing.T) {
		const (
			fbW         = 1920
			fbH         = 1080
			zrleRawSize = 5_930_000
		)
		retain := retainedBufferSize(fbW, fbH)
		var compressed bytes.Buffer
		zw, err := zlib.NewWriterLevel(&compressed, zlib.BestSpeed)
		if err != nil {
			t.Fatalf("zlib.NewWriterLevel: %v", err)
		}
		if _, err := zw.Write(make([]byte, zrleRawSize)); err != nil {
			t.Fatalf("zw.Write: %v", err)
		}
		if err := zw.Flush(); err != nil {
			t.Fatalf("zw.Flush: %v", err)
		}
		var zs zlibStream
		out1, err := zs.inflateRetained(compressed.Bytes(), maximumInflatedRectangle, retain)
		if err != nil {
			t.Fatalf("first inflate: %v", err)
		}
		if len(out1) != zrleRawSize {
			t.Fatalf("inflated len = %d, want %d", len(out1), zrleRawSize)
		}
		zs.trim(retain)
		if zs.output == nil || cap(zs.output) > retain {
			t.Fatalf("after 1080p ZRLE trim: output nil=%v cap=%d, want non-nil <= %d", zs.output == nil, cap(zs.output), retain)
		}
	})
}
