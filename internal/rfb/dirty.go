package rfb

import (
	"image"
	"math"
)

const (
	maxDirtyRects            = 16
	dirtyCollapseNumerator   = 65
	dirtyCollapseDenominator = 100
)

// dirtyRegion accumulates pixel-bearing update rectangles into at most maxDirtyRects
// pairwise non-overlapping rectangles, reusing its backing slice across frames.
type dirtyRegion struct {
	bounds image.Rectangle
	rects  []image.Rectangle
}

func rectArea(r image.Rectangle) int64 {
	return int64(r.Dx()) * int64(r.Dy())
}

func (r *dirtyRegion) reset() {
	r.bounds = image.Rectangle{}
	r.rects = r.rects[:0]
}

func (r *dirtyRegion) add(rect image.Rectangle) {
	if rect.Empty() {
		return
	}
	if r.bounds.Empty() {
		r.bounds = rect
		r.rects = append(r.rects[:0], rect)
		return
	}
	r.bounds = r.bounds.Union(rect)
	r.insert(rect)
	for len(r.rects) > maxDirtyRects {
		r.mergeMinWastePair()
	}
}

func (r *dirtyRegion) insert(candidate image.Rectangle) {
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
}

func (r *dirtyRegion) mergeMinWastePair() {
	bestI, bestJ := 0, 1
	bestWaste := int64(math.MaxInt64)
	bestUnionArea := int64(math.MaxInt64)
	n := len(r.rects)
	for i := 0; i < n; i++ {
		ai := rectArea(r.rects[i])
		for j := i + 1; j < n; j++ {
			unionArea := rectArea(r.rects[i].Union(r.rects[j]))
			waste := unionArea - ai - rectArea(r.rects[j])
			if waste < bestWaste || (waste == bestWaste && unionArea < bestUnionArea) {
				bestWaste = waste
				bestUnionArea = unionArea
				bestI, bestJ = i, j
			}
		}
	}
	merged := r.rects[bestI].Union(r.rects[bestJ])
	last := n - 1
	r.rects[bestJ] = r.rects[last]
	last--
	r.rects[bestI] = r.rects[last]
	r.rects = r.rects[:last]
	r.insert(merged)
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
	if len(r.rects) <= 1 {
		r.rects = append(r.rects[:0], r.bounds)
		return r.rects
	}
	boundsArea := rectArea(r.bounds)
	var totalArea int64
	for _, rect := range r.rects {
		totalArea += rectArea(rect)
	}
	if totalArea*dirtyCollapseDenominator > boundsArea*dirtyCollapseNumerator {
		r.rects = append(r.rects[:0], r.bounds)
	}
	return r.rects
}
