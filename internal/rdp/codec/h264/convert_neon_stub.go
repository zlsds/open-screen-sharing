//go:build !darwin || !arm64 || !cgo

package h264

import (
	"image"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func convertNV12Native(dst *bgra.Image, r image.Rectangle, p *picture) bool {
	return false
}

func convertYUV444Native(dst *bgra.Image, r image.Rectangle, f *frame444) bool {
	return false
}

func combineMainNative(f *frame444, p *picture, r image.Rectangle) bool {
	return false
}

func combineAuxV2Native(f *frame444, p *picture, r image.Rectangle) bool {
	return false
}
