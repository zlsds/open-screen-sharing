package libsharing

import (
	"encoding/binary"
	"image"
	"testing"
)

func TestPackDirtyRects(t *testing.T) {
	if got := packDirtyRects(nil, nil); got != nil {
		t.Fatalf("empty rects = %v, want nil", got)
	}
	if got := packDirtyRects(nil, []image.Rectangle{image.Rect(0, 0, 10, 10)}); got != nil {
		t.Fatalf("single rect = %v, want nil", got)
	}
	rects := []image.Rectangle{
		image.Rect(16, 2100, 32, 2132),
		image.Rect(3700, 0, 3820, 24),
	}
	buf := packDirtyRects(nil, rects)
	if len(buf) != 32 {
		t.Fatalf("len(buf) = %d, want 32", len(buf))
	}
	for i, want := range rects {
		off := i * 16
		x := int(int32(binary.LittleEndian.Uint32(buf[off:])))
		y := int(int32(binary.LittleEndian.Uint32(buf[off+4:])))
		w := int(int32(binary.LittleEndian.Uint32(buf[off+8:])))
		h := int(int32(binary.LittleEndian.Uint32(buf[off+12:])))
		if got := image.Rect(x, y, x+w, y+h); got != want {
			t.Fatalf("rect[%d] = %v, want %v", i, got, want)
		}
	}
	// Reuse backing buffer with 0 allocations.
	allocs := testing.AllocsPerRun(100, func() {
		buf = packDirtyRects(buf, rects)
	})
	if allocs != 0 {
		t.Fatalf("allocs = %v, want 0", allocs)
	}
}
