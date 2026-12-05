package h264

import (
	"bytes"
	"image"
	"math/rand/v2"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func referenceColor(y, u, v byte) [4]byte {
	cb, cr, luma := int(u)-128, int(v)-128, int(y)
	clamp := func(value int) byte { return byte(min(max(value, 0), 255)) }
	return [4]byte{
		clamp(luma + ((475 * cb) >> 8)),
		clamp(luma + ((-48*cb - 120*cr) >> 8)),
		clamp(luma + ((403 * cr) >> 8)),
		255,
	}
}

func referenceUnfilter(a, b, c, d byte) byte {
	value := min(max(4*int(a)-int(b)-int(c)-int(d), 0), 255)
	if difference := value - int(a); difference > -30 && difference < 30 {
		return a
	}
	return byte(value)
}

func TestYUVConversionPreservesDirtyRectangleAndColor(t *testing.T) {
	const width, height, yStride, uvStride = 80, 62, 91, 100
	const bgraStride = width*4 + 7
	random := rand.NewChaCha8([32]byte{44})
	nv12 := &picture{width: width, height: height, lumaStride: yStride, chromaStride: uvStride,
		luma: make([]byte, yStride*height), chroma: make([]byte, uvStride*height/2)}
	yuv444 := &frame444{}
	yuv444.ensure(width, height)
	for _, plane := range [][]byte{nv12.luma, nv12.chroma, yuv444.y, yuv444.u, yuv444.v} {
		_, _ = random.Read(plane)
	}
	for _, rect := range []image.Rectangle{
		image.Rect(0, 0, width, height),
		image.Rect(3, 1, 78, 60),
		image.Rect(1, 3, 2, 4),
		image.Rect(76, 58, 79, 61),
	} {
		for _, test := range []struct {
			name    string
			convert func(*bgra.Image, image.Rectangle)
			color   func(int, int) [4]byte
		}{
			{"NV12", func(dst *bgra.Image, r image.Rectangle) { convertNV12(dst, r, nv12) }, func(x, y int) [4]byte {
				uv := y/2*uvStride + (x &^ 1)
				return referenceColor(nv12.luma[y*yStride+x], nv12.chroma[uv], nv12.chroma[uv+1])
			}},
			{"YUV444", func(dst *bgra.Image, r image.Rectangle) { convertYUV444(dst, r, yuv444) }, func(x, y int) [4]byte {
				i := y*width + x
				u, v := yuv444.u[i], yuv444.v[i]
				if x&1 == 0 && y&1 == 0 {
					u = referenceUnfilter(u, yuv444.u[i+1], yuv444.u[i+width], yuv444.u[i+width+1])
					v = referenceUnfilter(v, yuv444.v[i+1], yuv444.v[i+width], yuv444.v[i+width+1])
				}
				return referenceColor(yuv444.y[i], u, v)
			}},
		} {
			dst := &bgra.Image{Width: width, Height: height, Stride: bgraStride, Pix: bytes.Repeat([]byte{0x7e}, bgraStride*height)}
			want := bytes.Clone(dst.Pix)
			for y := rect.Min.Y; y < rect.Max.Y; y++ {
				for x := rect.Min.X; x < rect.Max.X; x++ {
					pixel := test.color(x, y)
					copy(want[dst.Offset(x, y):], pixel[:])
				}
			}
			test.convert(dst, rect)
			if !bytes.Equal(dst.Pix, want) {
				for i := range want {
					if dst.Pix[i] != want[i] {
						t.Fatalf("%s %v differs at byte %d: got %d, want %d", test.name, rect, i, dst.Pix[i], want[i])
					}
				}
			}
		}
	}
}
