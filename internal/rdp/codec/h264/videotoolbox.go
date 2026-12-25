//go:build darwin && cgo

package h264

/*
#cgo LDFLAGS: -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation

#include <stdint.h>
#include <stdlib.h>
#include <TargetConditionals.h>
#include <VideoToolbox/VideoToolbox.h>

#define VT_MAX_PARAMETER_SETS 64
#define VT_MAX_SLOTS 2

typedef struct {
	VTDecompressionSessionRef session;
	CMVideoFormatDescriptionRef format;
	CVPixelBufferRef output[VT_MAX_SLOTS];
	OSStatus outputStatus[VT_MAX_SLOTS];
	uint8_t *staging[VT_MAX_SLOTS];
	size_t stagingCap[VT_MAX_SLOTS];
} vt_decoder;

typedef struct {
	uint8_t *luma;
	uint8_t *chroma;
	size_t lumaStride;
	size_t lumaHeight;
	size_t chromaStride;
	size_t chromaHeight;
	size_t width;
	size_t height;
} vt_planes;

static void vt_output(void *refcon, void *frameRefcon, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime pts, CMTime duration) {
	vt_decoder *d = refcon;
	uintptr_t slot = (uintptr_t)frameRefcon;
	if (slot >= VT_MAX_SLOTS) {
		slot = 0;
	}
	d->outputStatus[slot] = status;
	if (status == noErr && image != NULL) {
		if (d->output[slot] != NULL) {
			CVPixelBufferRelease(d->output[slot]);
		}
		d->output[slot] = CVPixelBufferRetain(image);
	}
}

static void vt_discard_outputs(vt_decoder *d) {
	for (size_t i = 0; i < VT_MAX_SLOTS; i++) {
		if (d->output[i] != NULL) {
			CVPixelBufferRelease(d->output[i]);
			d->output[i] = NULL;
		}
		d->outputStatus[i] = noErr;
	}
}

static void vt_invalidate(vt_decoder *d) {
	if (d->session != NULL) {
		VTDecompressionSessionInvalidate(d->session);
		CFRelease(d->session);
		d->session = NULL;
	}
	if (d->format != NULL) {
		CFRelease(d->format);
		d->format = NULL;
	}
	vt_discard_outputs(d);
}

static void vt_destroy(vt_decoder *d) {
	vt_invalidate(d);
	for (size_t i = 0; i < VT_MAX_SLOTS; i++) {
		if (d->staging[i] != NULL) {
			free(d->staging[i]);
			d->staging[i] = NULL;
			d->stagingCap[i] = 0;
		}
	}
}

static OSStatus vt_configure(vt_decoder *d, const uint8_t *data, const size_t *sizes, size_t count) {
	vt_invalidate(d);
	if (count > VT_MAX_PARAMETER_SETS) {
		return kCMFormatDescriptionError_InvalidParameter;
	}
	const uint8_t *sets[VT_MAX_PARAMETER_SETS];
	size_t offset = 0;
	for (size_t i = 0; i < count; i++) {
		sets[i] = data + offset;
		offset += sizes[i];
	}
	OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, count, sets, sizes, 4, &d->format);
	if (status != noErr) {
		d->format = NULL;
		return status;
	}
	// VideoToolbox rescales the samples when the requested range differs from
	// the VUI video_full_range_flag; requesting the signalled range keeps them raw.
	CFTypeRef fullRange = CMFormatDescriptionGetExtension(d->format, kCMFormatDescriptionExtension_FullRangeVideo);
	int32_t pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
	if (fullRange != NULL && CFGetTypeID(fullRange) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)fullRange)) {
		pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
	}
	CFNumberRef pixelFormatNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixelFormat);
	const void *attributeKeys[] = {kCVPixelBufferPixelFormatTypeKey};
	const void *attributeValues[] = {pixelFormatNumber};
	CFDictionaryRef attributes = CFDictionaryCreate(kCFAllocatorDefault, attributeKeys, attributeValues, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CFRelease(pixelFormatNumber);
	CFDictionaryRef specification = NULL;
#if TARGET_OS_OSX
	const void *specificationKeys[] = {kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder};
	const void *specificationValues[] = {kCFBooleanTrue};
	specification = CFDictionaryCreate(kCFAllocatorDefault, specificationKeys, specificationValues, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
#endif
	VTDecompressionOutputCallbackRecord callback = {vt_output, d};
	VTDecompressionSessionRef session = NULL;
	status = VTDecompressionSessionCreate(kCFAllocatorDefault, d->format, specification, attributes, &callback, &session);
	CFRelease(attributes);
	if (specification != NULL) {
		CFRelease(specification);
	}
	if (status != noErr) {
		vt_invalidate(d);
		return status;
	}
	d->session = session;
	VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
	return noErr;
}

static uint8_t *vt_staging(vt_decoder *d, size_t slot, size_t size) {
	if (slot >= VT_MAX_SLOTS || size == 0) {
		return NULL;
	}
	if (d->stagingCap[slot] < size) {
		size_t newCap = d->stagingCap[slot] ? d->stagingCap[slot] : 4096;
		while (newCap < size) {
			if (newCap > SIZE_MAX / 2) {
				newCap = size;
				break;
			}
			newCap *= 2;
		}
		uint8_t *grown = realloc(d->staging[slot], newCap);
		if (grown == NULL) {
			return NULL;
		}
		d->staging[slot] = grown;
		d->stagingCap[slot] = newCap;
	}
	return d->staging[slot];
}

typedef struct {
	void *image;
	OSStatus status;
} vt_picture;

static vt_picture vt_decode(vt_decoder *d, size_t size) {
	vt_picture picture = {NULL, noErr};
	CMBlockBufferRef block = NULL;
	picture.status = CMBlockBufferCreateWithMemoryBlock(
		kCFAllocatorDefault, d->staging[0], size, kCFAllocatorNull, NULL, 0, size, 0, &block);
	if (picture.status != noErr) {
		return picture;
	}
	CMSampleBufferRef sample = NULL;
	picture.status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, d->format, 1, 0, NULL, 1, &size, &sample);
	CFRelease(block);
	if (picture.status != noErr) {
		return picture;
	}
	if (d->output[0] != NULL) {
		CVPixelBufferRelease(d->output[0]);
		d->output[0] = NULL;
	}
	d->outputStatus[0] = noErr;
	VTDecodeInfoFlags info = 0;
	picture.status = VTDecompressionSessionDecodeFrame(d->session, sample, 0, (void *)0, &info);
	if (picture.status == noErr) {
		picture.status = VTDecompressionSessionWaitForAsynchronousFrames(d->session);
	}
	CFRelease(sample);
	if (picture.status == noErr) {
		picture.status = d->outputStatus[0];
	}
	picture.image = d->output[0];
	d->output[0] = NULL;
	return picture;
}

static OSStatus vt_submit_async(vt_decoder *d, size_t slot, size_t size) {
	if (slot >= VT_MAX_SLOTS) {
		return kVTParameterErr;
	}
	CMBlockBufferRef block = NULL;
	OSStatus status = CMBlockBufferCreateWithMemoryBlock(
		kCFAllocatorDefault, d->staging[slot], size, kCFAllocatorNull, NULL, 0, size, 0, &block);
	if (status != noErr) {
		return status;
	}
	CMSampleBufferRef sample = NULL;
	status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, d->format, 1, 0, NULL, 1, &size, &sample);
	CFRelease(block);
	if (status != noErr) {
		return status;
	}
	if (d->output[slot] != NULL) {
		CVPixelBufferRelease(d->output[slot]);
		d->output[slot] = NULL;
	}
	d->outputStatus[slot] = noErr;
	VTDecodeInfoFlags info = 0;
	status = VTDecompressionSessionDecodeFrame(
		d->session, sample, kVTDecodeFrame_EnableAsynchronousDecompression, (void *)(uintptr_t)slot, &info);
	CFRelease(sample);
	return status;
}

static OSStatus vt_wait(vt_decoder *d) {
	if (d->session == NULL) {
		return noErr;
	}
	return VTDecompressionSessionWaitForAsynchronousFrames(d->session);
}

static vt_picture vt_take_output(vt_decoder *d, size_t slot) {
	vt_picture picture = {NULL, noErr};
	if (slot >= VT_MAX_SLOTS) {
		picture.status = kVTParameterErr;
		return picture;
	}
	picture.status = d->outputStatus[slot];
	picture.image = d->output[slot];
	d->output[slot] = NULL;
	d->outputStatus[slot] = noErr;
	return picture;
}

static int vt_lock(void *buffer, vt_planes *planes) {
	OSType format = CVPixelBufferGetPixelFormatType(buffer);
	if (format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
		return -1;
	}
	if (CVPixelBufferGetPlaneCount(buffer) != 2) {
		return -1;
	}
	if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
		return -1;
	}
	planes->luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
	planes->chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
	planes->lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
	planes->lumaHeight = CVPixelBufferGetHeightOfPlane(buffer, 0);
	planes->chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
	planes->chromaHeight = CVPixelBufferGetHeightOfPlane(buffer, 1);
	planes->width = CVPixelBufferGetWidthOfPlane(buffer, 0);
	planes->height = CVPixelBufferGetHeightOfPlane(buffer, 0);
	if (planes->luma == NULL || planes->chroma == NULL) {
		CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
		return -1;
	}
	return 0;
}

static void vt_unlock(void *buffer) {
	CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
	CVPixelBufferRelease(buffer);
}
*/
import "C"

import (
	"bytes"
	"encoding/binary"
	"slices"
	"unsafe"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

const lengthPrefixSize = 4

type videoSession struct {
	decoder      *C.vt_decoder
	sequenceSets [][]byte
	pictureSets  [][]byte
	sample       [][]byte
	locked       []unsafe.Pointer
}

func Available() bool {
	return true
}

func (s *videoSession) ensureDecoder() error {
	if s.decoder != nil {
		return nil
	}
	s.decoder = (*C.vt_decoder)(C.calloc(1, C.size_t(unsafe.Sizeof(C.vt_decoder{}))))
	if s.decoder == nil {
		return E.New("h264: allocate VideoToolbox decoder: out of memory")
	}
	return nil
}

func (s *videoSession) collectUnits(units [][]byte) (sequenceSets, pictureSets [][]byte, sampleSize int, hasSlice, hasIDR bool) {
	s.sample = s.sample[:0]
	for _, unit := range units {
		switch unitType := unit[0] & 0x1F; unitType {
		case nalSPS:
			sequenceSets = append(sequenceSets, unit)
		case nalPPS:
			pictureSets = append(pictureSets, unit)
		case nalAUD, nalFiller:
		default:
			hasSlice = hasSlice || unitType >= nalSlice && unitType <= nalIDR
			hasIDR = hasIDR || unitType == nalIDR
			s.sample = append(s.sample, unit)
			sampleSize += lengthPrefixSize + len(unit)
		}
	}
	return
}

func (s *videoSession) configureIfNeeded(hasIDR bool) error {
	if s.decoder.session != 0 {
		return nil
	}
	if len(s.sequenceSets) == 0 || len(s.pictureSets) == 0 {
		return E.New("h264: slice before SPS and PPS")
	}
	if !hasIDR {
		return E.New("h264: waiting for an IDR picture")
	}
	parameterSets := append(slices.Clone(s.sequenceSets), s.pictureSets...)
	data := bytes.Join(parameterSets, nil)
	sizes := common.Map(parameterSets, func(set []byte) C.size_t {
		return C.size_t(len(set))
	})
	status := C.vt_configure(s.decoder, (*C.uint8_t)(unsafe.Pointer(&data[0])), &sizes[0], C.size_t(len(sizes)))
	if status != 0 {
		return E.New("h264: create VideoToolbox session: OSStatus ", int32(status))
	}
	return nil
}

func (s *videoSession) stageSample(slot int, sampleSize int) error {
	staging := C.vt_staging(s.decoder, C.size_t(slot), C.size_t(sampleSize))
	if staging == nil {
		clear(s.sample)
		return E.New("h264: allocate VideoToolbox staging buffer: out of memory")
	}
	data := unsafe.Slice((*byte)(unsafe.Pointer(staging)), sampleSize)
	for _, unit := range s.sample {
		binary.BigEndian.PutUint32(data, uint32(len(unit)))
		data = data[lengthPrefixSize+copy(data[lengthPrefixSize:], unit):]
	}
	clear(s.sample)
	return nil
}

func (s *videoSession) lockPicture(decoded C.vt_picture) (picture, bool, error) {
	buffer := decoded.image
	if decoded.status != 0 {
		if buffer != nil {
			C.CVPixelBufferRelease((*C.struct___CVBuffer)(buffer))
		}
		if decoded.status != C.kVTVideoDecoderBadDataErr {
			C.vt_invalidate(s.decoder)
		}
		return picture{}, false, E.New("h264: VideoToolbox decode: OSStatus ", int32(decoded.status))
	}
	if buffer == nil {
		return picture{}, false, E.New("h264: VideoToolbox returned no picture")
	}
	var planes C.vt_planes
	if C.vt_lock(buffer, &planes) != 0 {
		C.CVPixelBufferRelease((*C.struct___CVBuffer)(buffer))
		return picture{}, false, E.New("h264: unexpected VideoToolbox picture format")
	}
	pictureWidth, pictureHeight := uint64(planes.width), uint64(planes.height)
	chromaHeight := (pictureHeight + 1) / 2
	maxInt := uint64(^uint(0) >> 1)
	if pictureWidth == 0 || pictureHeight == 0 ||
		uint64(planes.lumaStride) < pictureWidth || uint64(planes.chromaStride) < (pictureWidth+1)&^1 ||
		uint64(planes.lumaHeight) < pictureHeight || uint64(planes.chromaHeight) < chromaHeight ||
		uint64(planes.lumaStride) > maxInt/pictureHeight || uint64(planes.chromaStride) > maxInt/chromaHeight {
		C.vt_unlock(buffer)
		return picture{}, false, E.New("h264: invalid VideoToolbox planes for a ", pictureWidth, "x", pictureHeight, " picture: luma ", uint64(planes.lumaStride), " bytes by ", uint64(planes.lumaHeight), " rows, chroma ", uint64(planes.chromaStride), " bytes by ", uint64(planes.chromaHeight), " rows")
	}
	s.locked = append(s.locked, buffer)
	lumaStride, chromaStride := int(planes.lumaStride), int(planes.chromaStride)
	return picture{
		luma:         unsafe.Slice((*byte)(unsafe.Pointer(planes.luma)), lumaStride*int(pictureHeight)),
		chroma:       unsafe.Slice((*byte)(unsafe.Pointer(planes.chroma)), chromaStride*int(chromaHeight)),
		lumaStride:   lumaStride,
		chromaStride: chromaStride,
		width:        int(pictureWidth),
		height:       int(pictureHeight),
	}, true, nil
}

func (s *videoSession) decode(units [][]byte, width, height int) (picture, bool, error) {
	sequenceSets, pictureSets, sampleSize, hasSlice, hasIDR := s.collectUnits(units)
	if err := s.ensureDecoder(); err != nil {
		clear(s.sample)
		return picture{}, false, err
	}
	if len(sequenceSets) > 0 && !slices.EqualFunc(sequenceSets, s.sequenceSets, bytes.Equal) {
		s.sequenceSets = common.Map(sequenceSets, bytes.Clone)
		C.vt_invalidate(s.decoder)
	}
	if len(pictureSets) > 0 && !slices.EqualFunc(pictureSets, s.pictureSets, bytes.Equal) {
		s.pictureSets = common.Map(pictureSets, bytes.Clone)
		C.vt_invalidate(s.decoder)
	}
	// CoreMedia reports the cropped size of a format description, so the coded size that
	// VideoToolbox allocates for can only be bounded through the SPS.
	if err := validateSequenceSets(s.sequenceSets, width, height); err != nil {
		clear(s.sample)
		return picture{}, false, err
	}
	if !hasSlice {
		clear(s.sample)
		return picture{}, false, nil
	}
	if err := s.configureIfNeeded(hasIDR); err != nil {
		clear(s.sample)
		return picture{}, false, err
	}
	if err := s.stageSample(0, sampleSize); err != nil {
		return picture{}, false, err
	}
	return s.lockPicture(C.vt_decode(s.decoder, C.size_t(sampleSize)))
}

// decodePair pipelines AVC444 main and auxiliary frames asynchronously through
// VideoToolbox using disjoint persistent staging buffers and a single
// VTDecompressionSessionWaitForAsynchronousFrames barrier so AppleAVD decodes
// both frames back-to-back without a serial CPU round-trip stall.
func (s *videoSession) decodePair(mainUnits [][]byte, splitAux func() ([][]byte, error), width, height int) (mainPic picture, hasMain bool, auxPic picture, hasAux bool, err error) {
	mainSPS, mainPPS, mainSize, mainHasSlice, mainHasIDR := s.collectUnits(mainUnits)
	if err = s.ensureDecoder(); err != nil {
		clear(s.sample)
		return
	}
	if len(mainSPS) > 0 && !slices.EqualFunc(mainSPS, s.sequenceSets, bytes.Equal) {
		s.sequenceSets = common.Map(mainSPS, bytes.Clone)
		C.vt_invalidate(s.decoder)
	}
	if len(mainPPS) > 0 && !slices.EqualFunc(mainPPS, s.pictureSets, bytes.Equal) {
		s.pictureSets = common.Map(mainPPS, bytes.Clone)
		C.vt_invalidate(s.decoder)
	}
	if err = validateSequenceSets(s.sequenceSets, width, height); err != nil {
		clear(s.sample)
		return
	}
	if !mainHasSlice {
		clear(s.sample)
		var auxUnits [][]byte
		auxUnits, err = splitAux()
		if err != nil {
			return
		}
		auxPic, hasAux, err = s.decode(auxUnits, width, height)
		return
	}
	if err = s.configureIfNeeded(mainHasIDR); err != nil {
		clear(s.sample)
		return
	}
	if err = s.stageSample(0, mainSize); err != nil {
		return
	}
	if status := C.vt_submit_async(s.decoder, 0, C.size_t(mainSize)); status != 0 {
		if status != C.kVTVideoDecoderBadDataErr {
			C.vt_invalidate(s.decoder)
		}
		err = E.New("h264: VideoToolbox decode: OSStatus ", int32(status))
		return
	}
	// Main is now decoding asynchronously in AppleAVD; parse and stage aux concurrently.
	auxUnits, splitErr := splitAux()
	if splitErr != nil {
		_ = C.vt_wait(s.decoder)
		C.vt_discard_outputs(s.decoder)
		err = splitErr
		return
	}
	auxSPS, auxPPS, auxSize, auxHasSlice, _ := s.collectUnits(auxUnits)
	paramsChanged := (len(auxSPS) > 0 && !slices.EqualFunc(auxSPS, s.sequenceSets, bytes.Equal)) ||
		(len(auxPPS) > 0 && !slices.EqualFunc(auxPPS, s.pictureSets, bytes.Equal))
	if paramsChanged || !auxHasSlice {
		clear(s.sample)
		waitStatus := C.vt_wait(s.decoder)
		out0 := C.vt_take_output(s.decoder, 0)
		if waitStatus != 0 {
			if out0.image != nil {
				C.CVPixelBufferRelease((*C.struct___CVBuffer)(out0.image))
			}
			C.vt_invalidate(s.decoder)
			err = E.New("h264: VideoToolbox decode: OSStatus ", int32(waitStatus))
			return
		}
		mainPic, hasMain, err = s.lockPicture(out0)
		if err != nil {
			return
		}
		if paramsChanged {
			auxPic, hasAux, err = s.decode(auxUnits, width, height)
		}
		return
	}
	if err = s.stageSample(1, auxSize); err != nil {
		_ = C.vt_wait(s.decoder)
		C.vt_discard_outputs(s.decoder)
		return
	}
	if status := C.vt_submit_async(s.decoder, 1, C.size_t(auxSize)); status != 0 {
		_ = C.vt_wait(s.decoder)
		C.vt_discard_outputs(s.decoder)
		if status != C.kVTVideoDecoderBadDataErr {
			C.vt_invalidate(s.decoder)
		}
		err = E.New("h264: VideoToolbox decode: OSStatus ", int32(status))
		return
	}
	waitStatus := C.vt_wait(s.decoder)
	out0 := C.vt_take_output(s.decoder, 0)
	out1 := C.vt_take_output(s.decoder, 1)
	if waitStatus != 0 {
		if out0.image != nil {
			C.CVPixelBufferRelease((*C.struct___CVBuffer)(out0.image))
		}
		if out1.image != nil {
			C.CVPixelBufferRelease((*C.struct___CVBuffer)(out1.image))
		}
		C.vt_invalidate(s.decoder)
		err = E.New("h264: VideoToolbox decode: OSStatus ", int32(waitStatus))
		return
	}
	mainPic, hasMain, err = s.lockPicture(out0)
	if err != nil {
		if out1.image != nil {
			C.CVPixelBufferRelease((*C.struct___CVBuffer)(out1.image))
		}
		return
	}
	auxPic, hasAux, err = s.lockPicture(out1)
	return
}

func (s *videoSession) release() {
	for _, buffer := range s.locked {
		C.vt_unlock(buffer)
	}
	clear(s.locked)
	s.locked = s.locked[:0]
}

func (s *videoSession) close() {
	if s.decoder == nil {
		return
	}
	s.release()
	C.vt_destroy(s.decoder)
	C.free(unsafe.Pointer(s.decoder))
	s.decoder = nil
}
