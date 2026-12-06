package rfb

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"image"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestDirtyRegionCoalescing(t *testing.T) {
	t.Run("sparse 4K cursor and clock stay disjoint", func(t *testing.T) {
		var r dirtyRegion
		cursor := image.Rect(16, 2100, 32, 2132)
		clock := image.Rect(3700, 0, 3820, 24)
		r.add(cursor)
		r.add(clock)
		rects := r.finish()
		if len(rects) != 2 {
			t.Fatalf("len(rects) = %d, want 2: %v", len(rects), rects)
		}
		if r.bounds != cursor.Union(clock) {
			t.Fatalf("bounds = %v, want %v", r.bounds, cursor.Union(clock))
		}
	})

	t.Run("overlapping and adjacent edge-sharing rects coalesce", func(t *testing.T) {
		var r dirtyRegion
		r.add(image.Rect(0, 0, 64, 64))
		r.add(image.Rect(64, 0, 128, 64)) // shares vertical edge
		r.add(image.Rect(0, 64, 128, 128)) // shares horizontal edge with merged 0..128x0..64
		r.add(image.Rect(10, 10, 20, 20))  // contained
		rects := r.finish()
		want := image.Rect(0, 0, 128, 128)
		if len(rects) != 1 || rects[0] != want {
			t.Fatalf("rects = %v, want [%v]", rects, want)
		}
	})

	t.Run("chain merge via bridging rect", func(t *testing.T) {
		var r dirtyRegion
		r.add(image.Rect(0, 0, 20, 20))
		r.add(image.Rect(40, 0, 60, 20))
		r.add(image.Rect(15, 0, 45, 20)) // bridges both
		rects := r.finish()
		want := image.Rect(0, 0, 60, 20)
		if len(rects) != 1 || rects[0] != want {
			t.Fatalf("rects = %v, want [%v]", rects, want)
		}
	})

	t.Run("more than 16 disjoint rects merge min-waste pairs and stay within cap", func(t *testing.T) {
		var r dirtyRegion
		var inputs []image.Rectangle
		for i := range maxDirtyRects + 1 {
			x := i * 100
			rect := image.Rect(x, 0, x+10, 10)
			inputs = append(inputs, rect)
			r.add(rect)
		}
		rects := r.finish()
		if len(rects) > maxDirtyRects || len(rects) < 2 {
			t.Fatalf("len(rects) = %d, want 2..%d: %v", len(rects), maxDirtyRects, rects)
		}
		for _, in := range inputs {
			covered := false
			for _, out := range rects {
				if in.In(out) {
					covered = true
					break
				}
			}
			if !covered {
				t.Fatalf("input %v not covered by %v", in, rects)
			}
		}
	})

	t.Run("2-cluster 20-rect 4K update stays sparse instead of full-screen collapse", func(t *testing.T) {
		var r dirtyRegion
		var inputs []image.Rectangle
		// 10 small rects near top-left + 10 small rects near bottom-right of 3840x2160.
		for i := range 10 {
			a := image.Rect(i*24, 10, i*24+16, 26)
			b := image.Rect(3500+i*24, 2100, 3500+i*24+16, 2116)
			inputs = append(inputs, a, b)
			r.add(a)
			r.add(b)
		}
		rects := r.finish()
		if len(rects) < 2 || len(rects) > maxDirtyRects {
			t.Fatalf("len(rects) = %d, want 2..%d (must not collapse 4K clusters): %v", len(rects), maxDirtyRects, rects)
		}
		var totalArea int64
		for i, a := range rects {
			totalArea += rectArea(a)
			for j := i + 1; j < len(rects); j++ {
				if a.Overlaps(rects[j]) {
					t.Fatalf("overlapping output rects %v and %v", a, rects[j])
				}
			}
		}
		boundsArea := rectArea(r.bounds)
		if totalArea*20 >= boundsArea {
			t.Fatalf("merged 2-cluster area %d is too large vs 4K bounds %d", totalArea, boundsArea)
		}
		for _, in := range inputs {
			covered := false
			for _, out := range rects {
				if in.In(out) {
					covered = true
					break
				}
			}
			if !covered {
				t.Fatalf("input %v not covered by %v", in, rects)
			}
		}
	})

	t.Run("area over 65 percent collapses to bounds", func(t *testing.T) {
		var r dirtyRegion
		// Two disjoint rects occupying 70% of 100x100 bounding box.
		r.add(image.Rect(0, 0, 100, 35))
		r.add(image.Rect(0, 65, 100, 100))
		rects := r.finish()
		want := image.Rect(0, 0, 100, 100)
		if len(rects) != 1 || rects[0] != want {
			t.Fatalf("rects = %v, want collapsed [%v]", rects, want)
		}
	})

	t.Run("deferred area check preserves sparse far-corner update", func(t *testing.T) {
		var r dirtyRegion
		// Locally >65% of their own bbox, until a far-corner rect arrives.
		r.add(image.Rect(0, 0, 100, 40))
		r.add(image.Rect(0, 50, 100, 90))
		r.add(image.Rect(3800, 2100, 3832, 2132))
		rects := r.finish()
		if len(rects) != 3 {
			t.Fatalf("len(rects) = %d, want 3: %v", len(rects), rects)
		}
	})
}

func TestReceiveRectanglesMultiRectDirty(t *testing.T) {
	fb := bgra.New(3840, 2160)
	var wire []byte
	appendRaw := func(x, y, w, h int) {
		wire = binary.BigEndian.AppendUint16(wire, uint16(x))
		wire = binary.BigEndian.AppendUint16(wire, uint16(y))
		wire = binary.BigEndian.AppendUint16(wire, uint16(w))
		wire = binary.BigEndian.AppendUint16(wire, uint16(h))
		wire = binary.BigEndian.AppendUint32(wire, uint32(EncodingRaw))
		wire = append(wire, make([]byte, w*h*4)...)
	}
	appendRaw(16, 2100, 16, 32)
	appendRaw(3700, 0, 120, 24)

	client := Client{
		stream:      &stream{source: bufio.NewReader(bytes.NewReader(wire))},
		framebuffer: fb,
	}
	update, err := client.receiveRectangles(2)
	if err != nil {
		t.Fatal(err)
	}
	wantDirty := Rectangle{X: 16, Y: 0, Width: 3804, Height: 2132}
	if update.Dirty != wantDirty {
		t.Fatalf("update.Dirty = %v, want %v", update.Dirty, wantDirty)
	}
	if len(update.DirtyRects) != 2 {
		t.Fatalf("len(update.DirtyRects) = %d, want 2: %v", len(update.DirtyRects), update.DirtyRects)
	}
}

func TestOptimizedDecodersBitExact(t *testing.T) {
	t.Run("blitThousands matches reference", func(t *testing.T) {
		const w, h = 19, 7 // odd width exercises both 4-pixel unrolled and tail loops
		data := make([]byte, w*h*2)
		for i := range w * h {
			binary.BigEndian.PutUint16(data[i*2:], uint16((i*257)&0x7fff))
		}
		got := bgra.New(w, h)
		blitThousands(got, 0, 0, w, h, data)
		for y := range h {
			for x := range w {
				val := uint32(binary.BigEndian.Uint16(data[(y*w+x)*2:]))
				ch := (val&0x7c00)<<9 | (val&0x03e0)<<6 | (val&0x001f)<<3
				want := 0xff000000 | ch | (ch>>5)&0x070707
				off := got.Offset(x, y)
				actual := binary.LittleEndian.Uint32(got.Pix[off:])
				if actual != want {
					t.Fatalf("pixel (%d,%d) = %#08x, want %#08x", x, y, actual, want)
				}
			}
		}
	})

	t.Run("ZRLE raw, packed palettes (1/2/4-bit), and RLE", func(t *testing.T) {
		const w, h = 13, 5 // non-multiple of 8 exercises both fast and tail paths
		var d decoders

		// 1. Raw (subencoding 0)
		raw := []byte{0}
		for i := range w * h {
			raw = append(raw, byte(i), byte(i+1), byte(i+2))
		}
		fb := bgra.New(w, h)
		if err := d.decodeZRLE(fb, 0, 0, w, h, raw); err != nil {
			t.Fatal(err)
		}
		for i := range w * h {
			x, y := i%w, i/w
			off := fb.Offset(x, y)
			if fb.Pix[off] != byte(i) || fb.Pix[off+1] != byte(i+1) || fb.Pix[off+2] != byte(i+2) || fb.Pix[off+3] != 0xff {
				t.Fatalf("raw pixel (%d,%d) mismatch: %v", x, y, fb.Pix[off:off+4])
			}
		}

		// 2. 1-bit palette (paletteSize=2)
		p2 := []byte{2, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60}
		rowBytes1 := (w + 7) / 8
		for y := range h {
			var row [2]byte
			for x := range w {
				if (x+y)%2 == 1 {
					row[x/8] |= 1 << (7 - x%8)
				}
			}
			p2 = append(p2, row[:rowBytes1]...)
		}
		if err := d.decodeZRLE(fb, 0, 0, w, h, p2); err != nil {
			t.Fatal(err)
		}
		for y := range h {
			for x := range w {
				want := uint32(0xff302010)
				if (x+y)%2 == 1 {
					want = 0xff605040
				}
				if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(x, y):]); got != want {
					t.Fatalf("palette2 (%d,%d) = %#08x, want %#08x", x, y, got, want)
				}
			}
		}

		// 3. 2-bit palette (paletteSize=4)
		p4 := []byte{4,
			0x01, 0x02, 0x03,
			0x11, 0x12, 0x13,
			0x21, 0x22, 0x23,
			0x31, 0x32, 0x33,
		}
		rowBytes2 := (w*2 + 7) / 8
		for y := range h {
			var row [4]byte
			for x := range w {
				idx := byte((x + y) % 4)
				row[x/4] |= idx << (6 - (x%4)*2)
			}
			p4 = append(p4, row[:rowBytes2]...)
		}
		if err := d.decodeZRLE(fb, 0, 0, w, h, p4); err != nil {
			t.Fatal(err)
		}
		wantP4 := [4]uint32{0xff030201, 0xff131211, 0xff232221, 0xff333231}
		for y := range h {
			for x := range w {
				if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(x, y):]); got != wantP4[(x+y)%4] {
					t.Fatalf("palette4 (%d,%d) = %#08x, want %#08x", x, y, got, wantP4[(x+y)%4])
				}
			}
		}

		// 4. 4-bit palette (paletteSize=8)
		p8 := []byte{8}
		var wantP8 [8]uint32
		for i := range 8 {
			p8 = append(p8, byte(i), byte(i+10), byte(i+20))
			wantP8[i] = 0xff000000 | uint32(i+20)<<16 | uint32(i+10)<<8 | uint32(i)
		}
		rowBytes4 := (w*4 + 7) / 8
		for y := range h {
			var row [8]byte
			for x := range w {
				idx := byte((x + y) % 8)
				if x%2 == 0 {
					row[x/2] |= idx << 4
				} else {
					row[x/2] |= idx
				}
			}
			p8 = append(p8, row[:rowBytes4]...)
		}
		if err := d.decodeZRLE(fb, 0, 0, w, h, p8); err != nil {
			t.Fatal(err)
		}
		for y := range h {
			for x := range w {
				if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(x, y):]); got != wantP8[(x+y)%8] {
					t.Fatalf("palette8 (%d,%d) = %#08x, want %#08x", x, y, got, wantP8[(x+y)%8])
				}
			}
		}

		// 5. RLE (subencoding 0x80: plain RLE with long and short runs)
		rle := []byte{0x80,
			0xaa, 0xbb, 0xcc, 9, // run of 10
			0x11, 0x22, 0x33, 0, // run of 1
			0x44, 0x55, 0x66, byte(w*h - 11 - 1), // remaining 54
		}
		if err := d.decodeZRLE(fb, 0, 0, w, h, rle); err != nil {
			t.Fatal(err)
		}
		if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(0, 0):]); got != 0xffccbbaa {
			t.Fatalf("rle[0] = %#08x", got)
		}
		if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(10, 0):]); got != 0xff332211 {
			t.Fatalf("rle[10] = %#08x", got)
		}
		if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(w-1, h-1):]); got != 0xff665544 {
			t.Fatalf("rle[last] = %#08x", got)
		}
	})
}

func BenchmarkDirtyRegionSparse4K(b *testing.B) {
	var r dirtyRegion
	cursor := image.Rect(16, 2100, 32, 2132)
	clock := image.Rect(3700, 0, 3820, 24)
	for b.Loop() {
		r.reset()
		r.add(cursor)
		r.add(clock)
		if len(r.finish()) != 2 {
			b.Fatal("expected 2 rects")
		}
	}
}
