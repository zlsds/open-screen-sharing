package h264

import (
	"image"
	"math/rand/v2"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func BenchmarkYUVToBGRA(b *testing.B) {
	const width, height = 1920, 1080
	dst := bgra.New(width, height)
	random := rand.NewChaCha8([32]byte{1})
	nv12 := &picture{width: width, height: height, lumaStride: width, chromaStride: width, luma: make([]byte, width*height), chroma: make([]byte, width*height/2)}
	yuv444 := &frame444{}
	yuv444.ensure(width, height)
	for _, plane := range [][]byte{nv12.luma, nv12.chroma, yuv444.y, yuv444.u, yuv444.v} {
		_, _ = random.Read(plane)
	}
	for _, rect := range []struct {
		name string
		rect image.Rectangle
	}{
		{"1080p", dst.Bounds()},
		{"OddDirtyRect", image.Rect(103, 101, 740, 461)},
	} {
		b.Run("NV12/"+rect.name, func(b *testing.B) {
			b.SetBytes(int64(rect.rect.Dx() * rect.rect.Dy() * 4))
			for b.Loop() {
				convertNV12(dst, rect.rect, nv12)
			}
		})
		b.Run("YUV444/"+rect.name, func(b *testing.B) {
			b.SetBytes(int64(rect.rect.Dx() * rect.rect.Dy() * 4))
			for b.Loop() {
				convertYUV444(dst, rect.rect, yuv444)
			}
		})
	}
}
