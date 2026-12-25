//go:build darwin && arm64 && cgo

package h264

/*
#include <arm_neon.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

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

static inline uint8x8_t reverse_filter_u8x8(uint8x8_t a, uint8x8_t b,
                                            uint8x8_t c, uint8x8_t d) {
	int16x8_t va = vreinterpretq_s16_u16(vmovl_u8(a));
	int16x8_t bcd = vaddq_s16(vreinterpretq_s16_u16(vaddl_u8(b, c)),
	                          vreinterpretq_s16_u16(vmovl_u8(d)));
	int16x8_t raw = vsubq_s16(vshlq_n_s16(va, 2), bcd);
	uint8x8_t filtered = vqmovun_s16(raw);
	uint8x8_t dist = vabd_u8(filtered, a);
	uint8x8_t keep = vclt_u8(dist, vdup_n_u8(30));
	return vbsl_u8(keep, a, filtered);
}

static inline void yuv444_pixels_16(uint8_t *dst, const uint8_t *luma,
                                    uint8x8_t u_lo, uint8x8_t u_hi,
                                    uint8x8_t v_lo, uint8x8_t v_hi) {
	int16x8_t c128 = vdupq_n_s16(128);
	int16x8_t cb0 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(u_lo)), c128);
	int16x8_t cr0 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(v_lo)), c128);
	int16x8_t cb1 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(u_hi)), c128);
	int16x8_t cr1 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(v_hi)), c128);

	int16x8_t r0 = chroma_component(cr0, 403);
	int16x8_t b0 = chroma_component(cb0, 475);
	int16x8_t g0 = vshrq_n_s16(vmlaq_n_s16(vmulq_n_s16(cb0, -48), cr0, -120), 8);

	int16x8_t r1 = chroma_component(cr1, 403);
	int16x8_t b1 = chroma_component(cb1, 475);
	int16x8_t g1 = vshrq_n_s16(vmlaq_n_s16(vmulq_n_s16(cb1, -48), cr1, -120), 8);

	uint8x16_t y = vld1q_u8(luma);
	int16x8_t y0 = vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(y)));
	int16x8_t y1 = vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(y)));

	uint8x16x4_t bgra = {{
		vcombine_u8(vqmovun_s16(vaddq_s16(y0, b0)), vqmovun_s16(vaddq_s16(y1, b1))),
		vcombine_u8(vqmovun_s16(vaddq_s16(y0, g0)), vqmovun_s16(vaddq_s16(y1, g1))),
		vcombine_u8(vqmovun_s16(vaddq_s16(y0, r0)), vqmovun_s16(vaddq_s16(y1, r1))),
		vdupq_n_u8(255)
	}};
	vst4q_u8(dst, bgra);
}

static void yuv444_to_bgra(uint8_t *dst, size_t dst_stride,
                           const uint8_t *y_plane, const uint8_t *u_plane, const uint8_t *v_plane,
                           size_t plane_stride, int first_y, int width, int height) {
	int y = 0;
	if ((first_y & 1) && y < height) {
		const uint8_t *y_row = y_plane;
		const uint8_t *u_row = u_plane;
		const uint8_t *v_row = v_plane;
		uint8_t *out = dst;
		for (int x = 0; x < width; x += 16) {
			uint8x16_t u = vld1q_u8(u_row + x);
			uint8x16_t v = vld1q_u8(v_row + x);
			yuv444_pixels_16(out + x * 4, y_row + x,
			                 vget_low_u8(u), vget_high_u8(u),
			                 vget_low_u8(v), vget_high_u8(v));
		}
		y++;
	}
	for (; y < height;) {
		int two_rows = y + 1 < height;
		const uint8_t *y_row = y_plane + y * plane_stride;
		const uint8_t *u_row = u_plane + y * plane_stride;
		const uint8_t *v_row = v_plane + y * plane_stride;
		const uint8_t *u_next = u_row + plane_stride;
		const uint8_t *v_next = v_row + plane_stride;
		uint8_t *out = dst + y * dst_stride;
		if (two_rows) {
			const uint8_t *y_next = y_row + plane_stride;
			uint8_t *out_next = out + dst_stride;
			for (int x = 0; x < width; x += 16) {
				uint8x8x2_t ut = vld2_u8(u_row + x);
				uint8x8x2_t ub = vld2_u8(u_next + x);
				uint8x8x2_t vt = vld2_u8(v_row + x);
				uint8x8x2_t vb = vld2_u8(v_next + x);
				uint8x8_t ue = reverse_filter_u8x8(ut.val[0], ut.val[1], ub.val[0], ub.val[1]);
				uint8x8_t ve = reverse_filter_u8x8(vt.val[0], vt.val[1], vb.val[0], vb.val[1]);
				yuv444_pixels_16(out + x * 4, y_row + x,
				                 vzip1_u8(ue, ut.val[1]), vzip2_u8(ue, ut.val[1]),
				                 vzip1_u8(ve, vt.val[1]), vzip2_u8(ve, vt.val[1]));
				yuv444_pixels_16(out_next + x * 4, y_next + x,
				                 vzip1_u8(ub.val[0], ub.val[1]), vzip2_u8(ub.val[0], ub.val[1]),
				                 vzip1_u8(vb.val[0], vb.val[1]), vzip2_u8(vb.val[0], vb.val[1]));
			}
			y += 2;
		} else {
			for (int x = 0; x < width; x += 16) {
				uint8x8x2_t ut = vld2_u8(u_row + x);
				uint8x8x2_t ub = vld2_u8(u_next + x);
				uint8x8x2_t vt = vld2_u8(v_row + x);
				uint8x8x2_t vb = vld2_u8(v_next + x);
				uint8x8_t ue = reverse_filter_u8x8(ut.val[0], ut.val[1], ub.val[0], ub.val[1]);
				uint8x8_t ve = reverse_filter_u8x8(vt.val[0], vt.val[1], vb.val[0], vb.val[1]);
				yuv444_pixels_16(out + x * 4, y_row + x,
				                 vzip1_u8(ue, ut.val[1]), vzip2_u8(ue, ut.val[1]),
				                 vzip1_u8(ve, vt.val[1]), vzip2_u8(ve, vt.val[1]));
			}
			y++;
		}
	}
}

static void combine_main_neon(uint8_t *y_dst, uint8_t *u_dst, uint8_t *v_dst, size_t dst_stride,
                              const uint8_t *luma, size_t y_stride,
                              const uint8_t *chroma, size_t uv_stride,
                              int first_y, int width, int height) {
	for (int y = 0; y < height;) {
		int two_rows = !((first_y + y) & 1) && y + 1 < height;
		const uint8_t *uv_row = chroma + ((first_y + y) / 2 - first_y / 2) * uv_stride;
		uint8_t *u_row = u_dst + y * dst_stride;
		uint8_t *v_row = v_dst + y * dst_stride;
		memcpy(y_dst + y * dst_stride, luma + y * y_stride, (size_t)width);
		if (two_rows) {
			memcpy(y_dst + (y + 1) * dst_stride, luma + (y + 1) * y_stride, (size_t)width);
			uint8_t *u_next = u_row + dst_stride;
			uint8_t *v_next = v_row + dst_stride;
			for (int x = 0; x < width; x += 16) {
				uint8x8x2_t uv = vld2_u8(uv_row + x);
				uint8x16_t uu = vcombine_u8(vzip1_u8(uv.val[0], uv.val[0]), vzip2_u8(uv.val[0], uv.val[0]));
				uint8x16_t vv = vcombine_u8(vzip1_u8(uv.val[1], uv.val[1]), vzip2_u8(uv.val[1], uv.val[1]));
				vst1q_u8(u_row + x, uu);
				vst1q_u8(v_row + x, vv);
				vst1q_u8(u_next + x, uu);
				vst1q_u8(v_next + x, vv);
			}
			y += 2;
		} else {
			for (int x = 0; x < width; x += 16) {
				uint8x8x2_t uv = vld2_u8(uv_row + x);
				uint8x16_t uu = vcombine_u8(vzip1_u8(uv.val[0], uv.val[0]), vzip2_u8(uv.val[0], uv.val[0]));
				uint8x16_t vv = vcombine_u8(vzip1_u8(uv.val[1], uv.val[1]), vzip2_u8(uv.val[1], uv.val[1]));
				vst1q_u8(u_row + x, uu);
				vst1q_u8(v_row + x, vv);
			}
			y++;
		}
	}
}

static void combine_aux_v2_neon(uint8_t *u_dst, uint8_t *v_dst, size_t dst_stride,
                                const uint8_t *luma, size_t y_stride, size_t half,
                                const uint8_t *chroma, size_t uv_stride, size_t quarter2,
                                int first_y, int width, int height) {
	for (int y = 0; y < height; y++) {
		int abs_y = first_y + y;
		const uint8_t *y_row = luma + y * y_stride;
		uint8_t *u_row = u_dst + y * dst_stride;
		uint8_t *v_row = v_dst + y * dst_stride;
		if ((abs_y & 1) == 0) {
			for (int x = 0; x < width; x += 16) {
				uint8x8x2_t cu = vld2_u8(u_row + x);
				uint8x8x2_t cv = vld2_u8(v_row + x);
				cu.val[1] = vld1_u8(y_row + (x >> 1));
				cv.val[1] = vld1_u8(y_row + half + (x >> 1));
				vst2_u8(u_row + x, cu);
				vst2_u8(v_row + x, cv);
			}
		} else {
			const uint8_t *uv_row = chroma + (abs_y / 2 - first_y / 2) * uv_stride;
			for (int x = 0; x < width; x += 16) {
				uint8x8x2_t u_out = {{ vld1_u8(uv_row + (x >> 1)), vld1_u8(y_row + (x >> 1)) }};
				uint8x8x2_t v_out = {{ vld1_u8(uv_row + quarter2 + (x >> 1)), vld1_u8(y_row + half + (x >> 1)) }};
				vst2_u8(u_row + x, u_out);
				vst2_u8(v_row + x, v_out);
			}
		}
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

func convertYUV444Native(dst *bgra.Image, r image.Rectangle, f *frame444) bool {
	left := (r.Min.X + 1) &^ 1
	width := (r.Max.X - left) &^ 15
	if width < 16 || width*r.Dy() < 1024 {
		return false
	}
	maxRow := r.Max.Y - 1
	if maxRow&1 == 0 {
		maxRow++
	}
	if maxRow >= f.height {
		return false
	}
	right := left + width
	dstFirst := dst.Offset(left, r.Min.Y)
	planeFirst := r.Min.Y*f.width + left
	planeEnd := maxRow*f.width + right
	out := dst.Pix[dstFirst:dst.Offset(right, r.Max.Y-1)]
	yPlane := f.y[planeFirst : (r.Max.Y-1)*f.width+right]
	uPlane := f.u[planeFirst:planeEnd]
	vPlane := f.v[planeFirst:planeEnd]
	C.yuv444_to_bgra(
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(out))), C.size_t(dst.Stride),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(yPlane))),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(uPlane))),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(vPlane))),
		C.size_t(f.width), C.int(r.Min.Y), C.int(width), C.int(r.Dy()),
	)
	convertYUV444Go(dst, image.Rect(r.Min.X, r.Min.Y, left, r.Max.Y), f)
	convertYUV444Go(dst, image.Rect(right, r.Min.Y, r.Max.X, r.Max.Y), f)
	return true
}

func combineMainNative(f *frame444, p *picture, r image.Rectangle) bool {
	if r.Min.X&1 != 0 {
		return false
	}
	width := (r.Max.X - r.Min.X) &^ 15
	if width < 16 || width*r.Dy() < 1024 {
		return false
	}
	right := r.Min.X + width
	dstFirst := r.Min.Y*f.width + r.Min.X
	dstEnd := (r.Max.Y-1)*f.width + right
	yFirst := r.Min.Y*p.lumaStride + r.Min.X
	yEnd := (r.Max.Y-1)*p.lumaStride + right
	uvFirst := r.Min.Y/2*p.chromaStride + r.Min.X
	uvEnd := (r.Max.Y-1)/2*p.chromaStride + right
	yDst := f.y[dstFirst:dstEnd]
	uDst := f.u[dstFirst:dstEnd]
	vDst := f.v[dstFirst:dstEnd]
	luma := p.luma[yFirst:yEnd]
	chroma := p.chroma[uvFirst:uvEnd]
	C.combine_main_neon(
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(yDst))),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(uDst))),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(vDst))),
		C.size_t(f.width),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(luma))), C.size_t(p.lumaStride),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(chroma))), C.size_t(p.chromaStride),
		C.int(r.Min.Y), C.int(width), C.int(r.Dy()),
	)
	combineMainGo(f, p, image.Rect(right, r.Min.Y, r.Max.X, r.Max.Y))
	return true
}

func combineAuxV2Native(f *frame444, p *picture, r image.Rectangle) bool {
	if r.Min.X&1 != 0 {
		return false
	}
	width := (r.Max.X - r.Min.X) &^ 15
	if width < 16 || width*r.Dy() < 1024 {
		return false
	}
	total := min((f.width+31)&^31, p.lumaStride, p.chromaStride)
	half := total / 2
	quarter2 := (total / 4) * 2
	right := r.Min.X + width
	if right/2 > total-half || quarter2+right/2 > total {
		return false
	}
	dstFirst := r.Min.Y*f.width + r.Min.X
	dstEnd := (r.Max.Y-1)*f.width + right
	yFirst := r.Min.Y*p.lumaStride + r.Min.X/2
	yEnd := (r.Max.Y-1)*p.lumaStride + half + right/2
	uvFirst := r.Min.Y/2*p.chromaStride + r.Min.X/2
	uvEnd := (r.Max.Y-1)/2*p.chromaStride + quarter2 + right/2
	uDst := f.u[dstFirst:dstEnd]
	vDst := f.v[dstFirst:dstEnd]
	luma := p.luma[yFirst:yEnd]
	chroma := p.chroma[uvFirst:uvEnd]
	C.combine_aux_v2_neon(
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(uDst))),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(vDst))),
		C.size_t(f.width),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(luma))), C.size_t(p.lumaStride), C.size_t(half),
		(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(chroma))), C.size_t(p.chromaStride), C.size_t(quarter2),
		C.int(r.Min.Y), C.int(width), C.int(r.Dy()),
	)
	combineAuxV2Go(f, p, image.Rect(right, r.Min.Y, r.Max.X, r.Max.Y))
	return true
}
