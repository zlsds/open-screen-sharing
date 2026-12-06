package rdp

import (
	"image"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

type dirtyTestEvents struct {
	Events
	updates []Update
}

func (e *dirtyTestEvents) FramebufferUpdated(update Update) {
	copied := Update{
		Rectangle:  update.Rectangle,
		DirtyRects: append([]image.Rectangle(nil), update.DirtyRects...),
		Hold:       update.Hold,
	}
	e.updates = append(e.updates, copied)
}

func TestRDPDirtyRegionMultiRect(t *testing.T) {
	events := &dirtyTestEvents{}
	g := &graphics{
		events:      events,
		framebuffer: bgra.New(3840, 2160),
	}
	g.width.Store(3840)
	g.height.Store(2160)

	cursor := image.Rect(16, 2100, 32, 2132)
	clock := image.Rect(3700, 0, 3820, 24)
	g.beginFrame()
	g.updated(cursor)
	g.updated(clock)
	g.endFrame()

	if len(events.updates) != 1 {
		t.Fatalf("updates = %d, want 1", len(events.updates))
	}
	got := events.updates[0]
	if got.Rectangle != cursor.Union(clock) {
		t.Fatalf("Rectangle = %v, want %v", got.Rectangle, cursor.Union(clock))
	}
	if len(got.DirtyRects) != 2 {
		t.Fatalf("len(DirtyRects) = %d, want 2: %v", len(got.DirtyRects), got.DirtyRects)
	}
}

func TestRDPDirtyRegionTwoCluster20Rect4K(t *testing.T) {
	var r dirtyRegion
	var inputs []image.Rectangle
	for i := range 10 {
		a := image.Rect(i*24, 10, i*24+16, 26)
		b := image.Rect(3500+i*24, 2100, 3500+i*24+16, 2116)
		inputs = append(inputs, a, b)
		r.add(a)
		r.add(b)
	}
	rects := r.finish()
	if len(rects) < 2 || len(rects) > maxDirtyRects {
		t.Fatalf("len(rects) = %d, want 2..%d: %v", len(rects), maxDirtyRects, rects)
	}
	var totalArea int64
	for i, a := range rects {
		totalArea += rectArea(a)
		for j := i + 1; j < len(rects); j++ {
			if a.Overlaps(rects[j]) {
				t.Fatalf("overlapping rects %v and %v", a, rects[j])
			}
		}
	}
	if totalArea*20 >= rectArea(r.bounds) {
		t.Fatalf("2-cluster merged area %d too large vs bounds %d", totalArea, rectArea(r.bounds))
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
}
