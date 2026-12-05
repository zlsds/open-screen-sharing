//go:build !darwin || !arm64 || !cgo

package h264

import (
	"image"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func convertNV12Native(dst *bgra.Image, r image.Rectangle, p *picture) bool {
	return false
}
