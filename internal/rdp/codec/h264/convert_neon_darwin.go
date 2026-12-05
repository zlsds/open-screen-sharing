//go:build darwin && arm64 && cgo

package h264

/*
#include <arm_neon.h>
#include <stdint.h>
#include <stddef.h>

static inline int16x8_t chroma_component(int16x8_t chroma, int coefficient) {
	int32x4_t lo = vmull_n_s16(vget_low_s16(chroma), coefficient);
	int32x4_t hi = vmull_n_s16(vget_high_s16(chroma), coefficient);
	return vcombine_s16(vshrn_n_s32(lo, 8), vshrn_n_s32(hi, 8));
}

static inline uint8x16_t component(int16x8_t y0, int16x8_t y1, int16x8_t offset) {
	int16x8x2_t pairs = vzipq_s16(offset, offset);
	return vcombine_u8(vqmovun_s16(vaddq_s16(y0, pairs.val[0])),
	                   vqmovun_s16(vaddq_s16(y1, pairs.val[1])));
}

static inline void nv12_pixels(uint8_t *dst, const uint8_t *luma,
                               int16x8_t red, int16x8_t green, int16x8_t blue) {
	uint8x16_t y = vld1q_u8(luma);
	int16x8_t y0 = vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(y)));
	int16x8_t y1 = vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(y)));
	uint8x16x4_t bgra = {{ component(y0, y1, blue), component(y0, y1, green),
	                       component(y0, y1, red), vdupq_n_u8(255) }};
	vst4q_u8(dst, bgra);
}

// Convert full groups of 16 pixels with the same integer shifts and saturation as Go.
static void nv12_to_bgra(uint8_t *dst, size_t dst_stride, const uint8_t *luma,
                         size_t y_stride, const uint8_t *chroma, size_t uv_stride,
                         int first_y, int width, int height) {
	for (int y = 0; y < height;) {
		int two_rows = !((first_y + y) & 1) && y + 1 < height;
		const uint8_t *uv_row = chroma + ((first_y + y) / 2 - first_y / 2) * uv_stride;
		const uint8_t *y_row = luma + y * y_stride;
		uint8_t *out = dst + y * dst_stride;
		for (int x = 0; x < width; x += 16) {
			uint8x8x2_t uv = vld2_u8(uv_row + x);
			int16x8_t u = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(uv.val[0])), vdupq_n_s16(128));
			int16x8_t v = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(uv.val[1])), vdupq_n_s16(128));
			int16x8_t red = chroma_component(v, 403);
			int16x8_t blue = chroma_component(u, 475);
			int16x8_t green = vshrq_n_s16(vmlaq_n_s16(vmulq_n_s16(u, -48), v, -120), 8);
			nv12_pixels(out + x * 4, y_row + x, red, green, blue);
			if (two_rows) {
				nv12_pixels(out + dst_stride + x * 4, y_row + y_stride + x, red, green, blue);
			}
		}
		y += 1 + two_rows;
	}
}
*/
import "C"

import (
	"image"
	"unsafe"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func convertNV12Native(dst *bgra.Image, r image.Rectangle, p *picture) bool {
	left := (r.Min.X + 1) &^ 1
	width := (r.Max.X - left) &^ 15
	if width < 16 || width*r.Dy() < 1024 {
		return false
	}
	right := left + width
	dstFirst := dst.Offset(left, r.Min.Y)
	yFirst := r.Min.Y*p.lumaStride + left
	uvFirst := r.Min.Y/2*p.chromaStride + left
	out := dst.Pix[dstFirst:dst.Offset(right, r.Max.Y-1)]
	luma := p.luma[yFirst : (r.Max.Y-1)*p.lumaStride+right]
	chroma := p.chroma[uvFirst : (r.Max.Y-1)/2*p.chromaStride+right]
	C.nv12_to_bgra(
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(out))), C.size_t(dst.Stride),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(luma))), C.size_t(p.lumaStride),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(chroma))), C.size_t(p.chromaStride),
		C.int(r.Min.Y), C.int(width), C.int(r.Dy()),
	)
	convertNV12Go(dst, image.Rect(r.Min.X, r.Min.Y, left, r.Max.Y), p)
	convertNV12Go(dst, image.Rect(right, r.Min.Y, r.Max.X, r.Max.Y), p)
	return true
}
