package rfb

import (
	"encoding/binary"
	"math"

	E "github.com/sagernet/sing/common/exceptions"
)

func setPixelFormatMessage(format PixelFormat) []byte {
	message := make([]byte, 20)
	format.encode(message[4:])
	return message
}

func setEncodingsMessage(encodings []Encoding) []byte {
	message := make([]byte, 4+4*len(encodings))
	message[0] = 2
	binary.BigEndian.PutUint16(message[2:], uint16(len(encodings)))
	for i, encoding := range encodings {
		binary.BigEndian.PutUint32(message[4+i*4:], uint32(encoding))
	}
	return message
}

func framebufferUpdateRequestMessage(incremental bool, width, height int) []byte {
	var message [10]byte
	message[0] = 3
	message[1] = boolByte(incremental)
	binary.BigEndian.PutUint16(message[6:], uint16(width))
	binary.BigEndian.PutUint16(message[8:], uint16(height))
	return message[:]
}

func keyEventMessage(down bool, keysym uint32) []byte {
	var message [8]byte
	message[0] = 4
	message[1] = boolByte(down)
	binary.BigEndian.PutUint32(message[4:], keysym)
	return message[:]
}

func pointerEventMessage(buttons uint8, x, y int) []byte {
	var message [6]byte
	message[0] = 5
	message[1] = buttons
	binary.BigEndian.PutUint16(message[2:], clampUint16(x))
	binary.BigEndian.PutUint16(message[4:], clampUint16(y))
	return message[:]
}

func clientCutTextMessage(text []byte) []byte {
	message := make([]byte, 8+len(text))
	message[0] = 6
	binary.BigEndian.PutUint32(message[4:], uint32(len(text)))
	copy(message[8:], text)
	return message
}

// Apple's RFBAutoFrameUpdate sends a 16-byte message 9 with the rectangle at byte 8
// (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
// _RFBAutoFrameUpdate 0x1cc068668..0x1cc06871c, 0x1cc0687a4..0x1cc0687b0).
func autoFramebufferUpdateMessage(intervalMicroseconds uint32, width, height int) []byte {
	var message [16]byte
	message[0] = 0x09
	binary.BigEndian.PutUint16(message[2:], 1)
	binary.BigEndian.PutUint32(message[4:], intervalMicroseconds)
	binary.BigEndian.PutUint16(message[12:], uint16(width))
	binary.BigEndian.PutUint16(message[14:], uint16(height))
	return message[:]
}

func viewerInfoMessage() []byte {
	message := make([]byte, 66)
	message[0] = 0x21
	binary.BigEndian.PutUint16(message[2:], 62)
	binary.BigEndian.PutUint16(message[4:], 1)
	for i, value := range []uint32{2, 6, 1, 0, 26, 6, 2} {
		binary.BigEndian.PutUint32(message[6+i*4:], value)
	}
	bitmap := message[34:]
	bitmap[0] = 0xb0
	bitmap[2] = 0x0c
	bitmap[3] = 0x03
	bitmap[4] = 0x90
	bitmap[10] = 0x40
	return message
}

func setModeMessage(mode Mode) []byte {
	var message [4]byte
	message[0] = 0x0a
	binary.BigEndian.PutUint16(message[2:], uint16(mode))
	return message[:]
}

func autoPasteboardMessage(enabled bool) []byte {
	selector := byte(2)
	if enabled {
		selector = 1
	}
	return []byte{0x15, 0, 0, selector, 0, 0, 0, 0}
}

// Apple's RFBSetDisplay sends message 0x0d with the selector at byte 1 and a
// big-endian display ID at byte 4 (ScreenSharing 776.27, macOS 27.0.1 26A434,
// UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50, _RFBSetDisplay 0x1cc066c1c..0x1cc066c3c).
func setDisplayMessage(id uint32) []byte {
	var message [8]byte
	message[0] = 0x0d
	message[1] = boolByte(id == 0)
	binary.BigEndian.PutUint32(message[4:], id)
	return message[:]
}

// SkyLight refuses an SLVirtualDisplayConfiguration whose maximumSizeInPixels is above
// IOSurfaceGetPropertyMaximum for kIOSurfaceWidth or kIOSurfaceHeight (SkyLight 953.5.5,
// macOS 27.0.1 26A434, UUID 8A3B348E-4637-3685-92D0-6CBC2F36A234,
// supports_size_in_pixels(SLVirtualDisplaySize) 0x187367650..0x1873676b8,
// -[SLVirtualDisplayConfiguration initWithName:vendorID:productID:serialNumber:sizeInMillimeters:maximumSizeInPixels:chromaticities:error:]
// 0x187367280..0x187367284; SkyLight 957.7.4, macOS 27.2 26B5101f,
// UUID 357EAA23-454A-3633-8728-1DFBC79D9E92,
// supports_size_in_pixels(SLVirtualDisplaySize) 0x182969858..0x1829698c0,
// -[SLVirtualDisplayConfiguration initWithName:vendorID:productID:serialNumber:sizeInMillimeters:maximumSizeInPixels:chromaticities:error:]
// 0x182969488..0x18296948c). That maximum was 16384×16384 (observed on Mac14,3, macOS 27.0.1
// 26A434, and on Mac16,8, macOS 27.2 26B5101f).
const VirtualDisplayLargestSide = 16384

func CheckVirtualDisplay(width, height int, density float64) error {
	if density != 1 && density != 2 {
		return E.New("rfb: virtual display density ", density, "; the Mac takes 1 or 2")
	}
	if width <= 0 || height <= 0 {
		return E.New("rfb: virtual display of ", width, "x", height, " points")
	}
	return nil
}

// Apple's message 0x1d uses a 0x9c-byte display header and 0x1c-byte modes.
// The viewer sets descriptor flag bit 0 for dynamic resolution and mode flag bit 0
// for HDR. The wire builder takes the per-axis maximum pixel dimensions across modes
// (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
// _RFBSetDisplayConfiguration 0x1cc148bd8..0x1cc148bf0, 0x1cc148d48..0x1cc148f24,
// 0x1cc149000..0x1cc1490d4, -[SSSession stConfigureVirtualDisplaysWithDimensions:]
// 0x1cc0d9410..0x1cc0d9420, 0x1cc0d9664..0x1cc0d998c).
// ScreensharingAgent forwards the received maximum to SLVirtualDisplayConfiguration as
// maximumSizeInPixels (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434,
// UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3,
// -[SSAgentVirtualDisplay initVirtualDisplay:displayInfo:blankScreen:dynamicResolution:]
// 0x1000025b0..0x1000025b4, 0x1000026f8..0x10000274c).
func virtualDisplayMessage(width, height int, density float64, maximumWidth, maximumHeight int, refreshRate float64, hdr bool) ([]byte, error) {
	err := CheckVirtualDisplay(width, height, density)
	if err != nil {
		return nil, err
	}
	pixelWidth := int(float64(width) * density)
	pixelHeight := int(float64(height) * density)
	maximumWidth = max(min(maximumWidth, VirtualDisplayLargestSide), pixelWidth)
	maximumHeight = max(min(maximumHeight, VirtualDisplayLargestSide), pixelHeight)
	const (
		descriptorHead = 0x9c
		modeSize       = 0x1c
	)
	body := binary.BigEndian.AppendUint16(nil, 1)
	body = binary.BigEndian.AppendUint16(body, 1)
	body = binary.BigEndian.AppendUint32(body, 0)
	descriptor := binary.BigEndian.AppendUint16(nil, descriptorHead+modeSize)
	descriptor = append(descriptor, make([]byte, 0x7a-2)...)
	descriptor = binary.BigEndian.AppendUint32(descriptor, 1)
	descriptor = binary.BigEndian.AppendUint32(descriptor, 4)
	millimetres := func(points int) uint32 {
		return math.Float32bits(float32(points) / 132 * 25.4)
	}
	descriptor = binary.BigEndian.AppendUint32(descriptor, millimetres(width))
	descriptor = binary.BigEndian.AppendUint32(descriptor, millimetres(height))
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(maximumWidth))
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(maximumHeight))
	descriptor = binary.BigEndian.AppendUint16(descriptor, 0)
	descriptor = binary.BigEndian.AppendUint16(descriptor, 0)
	descriptor = binary.BigEndian.AppendUint32(descriptor, 7)
	descriptor = binary.BigEndian.AppendUint16(descriptor, 1)
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(pixelWidth))
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(pixelHeight))
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(width))
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(height))
	descriptor = binary.BigEndian.AppendUint64(descriptor, math.Float64bits(refreshRate))
	descriptor = binary.BigEndian.AppendUint32(descriptor, uint32(boolByte(hdr)))
	body = append(body, descriptor...)
	message := []byte{0x1d, 0}
	message = binary.BigEndian.AppendUint16(message, uint16(len(body)))
	return append(message, body...), nil
}

func clampUint16(value int) uint16 {
	return uint16(min(max(value, 0), math.MaxUint16))
}
