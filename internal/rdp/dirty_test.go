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
