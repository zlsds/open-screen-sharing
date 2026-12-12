package dirtyregion

import (
	"image"
	"testing"
)

func TestDirtyRegionCoalescing(t *testing.T) {
	t.Run("sparse 4K cursor and clock stay disjoint", func(t *testing.T) {
		var r Region
		cursor := image.Rect(16, 2100, 32, 2132)
		clock := image.Rect(3700, 0, 3820, 24)
		r.Add(cursor)
		r.Add(clock)
		rects := r.Finish()
		if len(rects) != 2 {
			t.Fatalf("len(rects) = %d, want 2: %v", len(rects), rects)
		}
		if r.Bounds() != cursor.Union(clock) {
			t.Fatalf("bounds = %v, want %v", r.Bounds(), cursor.Union(clock))
		}
	})

	t.Run("overlapping and adjacent edge-sharing rects coalesce", func(t *testing.T) {
		var r Region
		r.Add(image.Rect(0, 0, 64, 64))
		r.Add(image.Rect(64, 0, 128, 64)) // shares vertical edge
		r.Add(image.Rect(0, 64, 128, 128)) // shares horizontal edge with merged 0..128x0..64
		r.Add(image.Rect(10, 10, 20, 20))  // contained
		rects := r.Finish()
		want := image.Rect(0, 0, 128, 128)
		if len(rects) != 1 || rects[0] != want {
			t.Fatalf("rects = %v, want [%v]", rects, want)
		}
	})

	t.Run("chain merge via bridging rect", func(t *testing.T) {
		var r Region
		r.Add(image.Rect(0, 0, 20, 20))
		r.Add(image.Rect(40, 0, 60, 20))
		r.Add(image.Rect(15, 0, 45, 20)) // bridges both
		rects := r.Finish()
		want := image.Rect(0, 0, 60, 20)
		if len(rects) != 1 || rects[0] != want {
			t.Fatalf("rects = %v, want [%v]", rects, want)
		}
	})

	t.Run("more than 16 disjoint rects merge min-waste pairs and stay within cap", func(t *testing.T) {
		var r Region
		var inputs []image.Rectangle
		for i := range MaxRects + 1 {
			x := i * 100
			rect := image.Rect(x, 0, x+10, 10)
			inputs = append(inputs, rect)
			r.Add(rect)
		}
		rects := r.Finish()
		if len(rects) > MaxRects || len(rects) < 2 {
			t.Fatalf("len(rects) = %d, want 2..%d: %v", len(rects), MaxRects, rects)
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
		var r Region
		var inputs []image.Rectangle
		for i := range 10 {
			a := image.Rect(i*24, 10, i*24+16, 26)
			b := image.Rect(3500+i*24, 2100, 3500+i*24+16, 2116)
			inputs = append(inputs, a, b)
			r.Add(a)
			r.Add(b)
		}
		rects := r.Finish()
		if len(rects) < 2 || len(rects) > MaxRects {
			t.Fatalf("len(rects) = %d, want 2..%d (must not collapse 4K clusters): %v", len(rects), MaxRects, rects)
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
		boundsArea := rectArea(r.Bounds())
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
		var r Region
		r.Add(image.Rect(0, 0, 100, 35))
		r.Add(image.Rect(0, 65, 100, 100))
		rects := r.Finish()
		want := image.Rect(0, 0, 100, 100)
		if len(rects) != 1 || rects[0] != want {
			t.Fatalf("rects = %v, want collapsed [%v]", rects, want)
		}
	})

	t.Run("deferred area check preserves sparse far-corner update", func(t *testing.T) {
		var r Region
		r.Add(image.Rect(0, 0, 100, 40))
		r.Add(image.Rect(0, 50, 100, 90))
		r.Add(image.Rect(3800, 2100, 3832, 2132))
		rects := r.Finish()
		if len(rects) != 3 {
			t.Fatalf("len(rects) = %d, want 3: %v", len(rects), rects)
		}
	})
}

func BenchmarkDirtyRegionSparse4K(b *testing.B) {
	var r Region
	cursor := image.Rect(16, 2100, 32, 2132)
	clock := image.Rect(3700, 0, 3820, 24)
	for b.Loop() {
		r.Reset()
		r.Add(cursor)
		r.Add(clock)
		if len(r.Finish()) != 2 {
			b.Fatal("expected 2 rects")
		}
	}
}
