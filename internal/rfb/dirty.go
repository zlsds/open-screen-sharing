package rfb

import "image"

const (
	maxDirtyRects           = 16
	dirtyCollapseNumerator  = 65
	dirtyCollapseDenominator = 100
)

// dirtyRegion accumulates pixel-bearing update rectangles into at most maxDirtyRects
// pairwise non-overlapping rectangles, reusing its backing slice across frames.
type dirtyRegion struct {
	bounds    image.Rectangle
	rects     []image.Rectangle
	collapsed bool
}

func (r *dirtyRegion) reset() {
	r.bounds = image.Rectangle{}
	r.rects = r.rects[:0]
	r.collapsed = false
}

func (r *dirtyRegion) add(rect image.Rectangle) {
	if rect.Empty() {
		return
	}
	if r.bounds.Empty() {
		r.bounds = rect
		r.rects = append(r.rects[:0], rect)
		r.collapsed = false
		return
	}
	r.bounds = r.bounds.Union(rect)
	if r.collapsed {
		return
	}
	candidate := rect
	merged := true
	for merged {
		merged = false
		for i := 0; i < len(r.rects); {
			existing := r.rects[i]
			if candidate.In(existing) {
				return
			}
			if existing.In(candidate) {
				last := len(r.rects) - 1
				r.rects[i] = r.rects[last]
				r.rects = r.rects[:last]
				continue
			}
			if dirtyRectsCoalesce(candidate, existing) {
				candidate = candidate.Union(existing)
				last := len(r.rects) - 1
				r.rects[i] = r.rects[last]
				r.rects = r.rects[:last]
				merged = true
				break
			}
			i++
		}
	}
	r.rects = append(r.rects, candidate)
	if len(r.rects) > maxDirtyRects {
		r.collapsed = true
		r.rects = r.rects[:0]
	}
}

func dirtyRectsCoalesce(a, b image.Rectangle) bool {
	if a.Overlaps(b) {
		return true
	}
	if a.Min.X == b.Min.X && a.Max.X == b.Max.X && (a.Max.Y == b.Min.Y || b.Max.Y == a.Min.Y) {
		return true
	}
	if a.Min.Y == b.Min.Y && a.Max.Y == b.Max.Y && (a.Max.X == b.Min.X || b.Max.X == a.Min.X) {
		return true
	}
	return false
}

func (r *dirtyRegion) finish() []image.Rectangle {
	if r.bounds.Empty() {
		return nil
	}
	if r.collapsed || len(r.rects) <= 1 {
		r.rects = append(r.rects[:0], r.bounds)
		return r.rects
	}
	boundsArea := int64(r.bounds.Dx()) * int64(r.bounds.Dy())
	var totalArea int64
	for _, rect := range r.rects {
		totalArea += int64(rect.Dx()) * int64(rect.Dy())
	}
	if totalArea*dirtyCollapseDenominator > boundsArea*dirtyCollapseNumerator {
		r.rects = append(r.rects[:0], r.bounds)
	}
	return r.rects
}
