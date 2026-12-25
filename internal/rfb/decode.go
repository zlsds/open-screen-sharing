package rfb

import (
	"encoding/binary"
	"image"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/mvs"
	E "github.com/sagernet/sing/common/exceptions"
)

const (
	maximumCompressedRectangle = 128 << 20
	maximumInflatedRectangle   = 512 << 20
	maximumRetainedBuffer      = 4 << 20
)

type decoders struct {
	zlib      zlibStream
	zrle      zlibStream
	halftone  zlibStream
	gray      zlibStream
	thousands zlibStream
	mvs       *mvs.Decoder
	payload   []byte
	tile      []byte
}

func retainedBufferSize(width, height int) int {
	if width <= 0 || height <= 0 {
		return maximumRetainedBuffer
	}
	fbBytes := int64(width) * int64(height) * 4
	// Allow slice-growth headroom above a full framebuffer (e.g. 1.25x for
	// full-frame ZRLE/Zlib) while keeping small framebuffers capped at 4 MiB.
	retain := fbBytes + fbBytes/4 + 64<<10
	if retain < maximumRetainedBuffer {
		return maximumRetainedBuffer
	}
	if retain > maximumInflatedRectangle {
		return maximumInflatedRectangle
	}
	return int(retain)
}

func (d *decoders) resetMVS(width, height int) {
	if d.mvs == nil {
		d.mvs = mvs.NewDecoder()
	}
	d.mvs.Reset(width, height)
	d.trimAll(retainedBufferSize(width, height))
}

func (d *decoders) trimAll(retain int) {
	d.trimPayload(retain)
	d.zlib.trim(retain)
	d.zrle.trim(retain)
	d.halftone.trim(retain)
	d.gray.trim(retain)
	d.thousands.trim(retain)
}

func (d *decoders) trimPayload(retain int) {
	if retain < maximumRetainedBuffer {
		retain = maximumRetainedBuffer
	}
	if cap(d.payload) > retain {
		d.payload = nil
	}
}

func (d *decoders) readPayload(input *stream) ([]byte, error) {
	length, err := input.u32()
	if err != nil {
		return nil, err
	}
	if length > maximumCompressedRectangle {
		return nil, E.New("rfb: compressed payload of ", length, " bytes is over the ", maximumCompressedRectangle, "-byte limit")
	}
	if cap(d.payload) < int(length) {
		d.payload = make([]byte, length)
	}
	payload := d.payload[:length]
	return payload, input.readFull(payload)
}

func (d *decoders) decode(input *stream, framebuffer *bgra.Image, rectangle Rectangle) error {
	x, y, width, height := rectangle.X, rectangle.Y, rectangle.Width, rectangle.Height
	retain := maximumRetainedBuffer
	if framebuffer != nil {
		retain = retainedBufferSize(framebuffer.Width, framebuffer.Height)
	}
	switch rectangle.Encoding {
	case EncodingRaw:
		return decodeRaw(input, framebuffer, x, y, width, height)
	case EncodingCopyRect:
		source, err := input.u32()
		if err != nil {
			return err
		}
		framebuffer.Copy(image.Pt(x, y), framebuffer, image.Rect(int(source>>16), int(source&0xffff), int(source>>16)+width, int(source&0xffff)+height))
		return nil
	case EncodingHextile:
		return d.decodeHextile(input, framebuffer, x, y, width, height)
	case EncodingZlib, EncodingAppleHalftone, EncodingAppleGray, EncodingAppleThousands:
		payload, err := d.readPayload(input)
		if err != nil {
			d.trimPayload(retain)
			return err
		}
		var zlib *zlibStream
		var rowBytes int
		switch rectangle.Encoding {
		case EncodingZlib:
			zlib, rowBytes = &d.zlib, width*4
		case EncodingAppleHalftone:
			zlib, rowBytes = &d.halftone, (width+7)/8
		case EncodingAppleGray:
			zlib, rowBytes = &d.gray, (width+1)/2
		default:
			zlib, rowBytes = &d.thousands, width*2
		}
		expected := int64(rowBytes) * int64(height)
		if expected < 0 || expected > maximumInflatedRectangle {
			d.trimPayload(retain)
			return E.New("rfb: rectangle of ", width, "x", height, " (", expected, " bytes) is over the ", maximumInflatedRectangle, "-byte limit")
		}
		data, err := zlib.inflateRetained(payload, int(expected), retain)
		d.trimPayload(retain)
		if err != nil {
			zlib.trim(retain)
			return err
		}
		if len(data) != int(expected) {
			zlib.trim(retain)
			return E.New("rfb: inflated ", len(data), " bytes, want ", expected)
		}
		switch rectangle.Encoding {
		case EncodingZlib:
			blitPixels(framebuffer, x, y, width, height, data)
		case EncodingAppleHalftone:
			blitHalftone(framebuffer, x, y, width, height, data, rowBytes)
		case EncodingAppleGray:
			blitGray(framebuffer, x, y, width, height, data, rowBytes)
		default:
			blitThousands(framebuffer, x, y, width, height, data)
		}
		zlib.trim(retain)
		return nil
	case EncodingZRLE:
		payload, err := d.readPayload(input)
		if err != nil {
			d.trimPayload(retain)
			return err
		}
		data, err := d.zrle.inflateRetained(payload, maximumInflatedRectangle, retain)
		d.trimPayload(retain)
		if err != nil {
			d.zrle.trim(retain)
			return err
		}
		err = d.decodeZRLE(framebuffer, x, y, width, height, data)
		d.zrle.trim(retain)
		return err
	case EncodingMVS:
		payload, err := d.readPayload(input)
		if err != nil {
			d.trimPayload(retain)
			return err
		}
		err = d.mvs.Decode(payload, x, y, width, height, framebuffer)
		d.trimPayload(retain)
		return err
	default:
		return E.New("rfb: not a pixel encoding")
	}
}

func decodeRaw(input *stream, framebuffer *bgra.Image, x, y, width, height int) error {
	rect := image.Rect(x, y, x+width, y+height)
	clipped := rect.Intersect(framebuffer.Bounds())
	rowBytes := width * 4
	if clipped.Empty() {
		return input.discard(rowBytes * height)
	}
	if clipped == rect && x == 0 && framebuffer.Stride == rowBytes {
		offset := y * framebuffer.Stride
		pixels := framebuffer.Pix[offset : offset+rowBytes*height]
		if err := input.readFull(pixels); err != nil {
			return err
		}
		setOpaque(pixels)
		return nil
	}
	if err := input.discard((clipped.Min.Y - y) * rowBytes); err != nil {
		return err
	}
	prefix := (clipped.Min.X - x) * 4
	suffix := (x + width - clipped.Max.X) * 4
	for line := clipped.Min.Y; line < clipped.Max.Y; line++ {
		if err := input.discard(prefix); err != nil {
			return err
		}
		offset := framebuffer.Offset(clipped.Min.X, line)
		row := framebuffer.Pix[offset : offset+clipped.Dx()*4]
		if err := input.readFull(row); err != nil {
			return err
		}
		setOpaque(row)
		if err := input.discard(suffix); err != nil {
			return err
		}
	}
	return input.discard((y + height - clipped.Max.Y) * rowBytes)
}

func setOpaque(pixels []byte) {
	for len(pixels) >= 16 {
		_ = pixels[15]
		pixels[3], pixels[7], pixels[11], pixels[15] = 0xff, 0xff, 0xff, 0xff
		pixels = pixels[16:]
	}
	for i := 3; i < len(pixels); i += 4 {
		pixels[i] = 0xff
	}
}

func blitPixels(framebuffer *bgra.Image, x, y, width, height int, data []byte) {
	clipped := image.Rect(x, y, x+width, y+height).Intersect(framebuffer.Bounds())
	clippedX, clippedY, clippedWidth, clippedHeight := clipped.Min.X, clipped.Min.Y, clipped.Dx(), clipped.Dy()
	for line := 0; line < clippedHeight; line++ {
		sourceOffset := ((clippedY-y+line)*width + clippedX - x) * 4
		source := data[sourceOffset : sourceOffset+clippedWidth*4]
		targetOffset := (clippedY+line)*framebuffer.Stride + clippedX*4
		target := framebuffer.Pix[targetOffset : targetOffset+clippedWidth*4]
		copy(target, source)
		setOpaque(target)
	}
}

var halftonePixels = func() [256][32]byte {
	var table [256][32]byte
	for value := range table {
		for bit := range 8 {
			pixel := 0xff000000 | uint32(value>>(7-bit)&1)*0xffffff
			binary.LittleEndian.PutUint32(table[value][bit*4:], pixel)
		}
	}
	return table
}()

func blitHalftone(framebuffer *bgra.Image, x, y, width, height int, data []byte, rowBytes int) {
	clipped := image.Rect(x, y, x+width, y+height).Intersect(framebuffer.Bounds())
	if clipped.Empty() {
		return
	}
	left := clipped.Min.X - x
	for line := clipped.Min.Y; line < clipped.Max.Y; line++ {
		row := data[(line-y)*rowBytes+left/8:]
		target := framebuffer.Pix[framebuffer.Offset(clipped.Min.X, line):][:clipped.Dx()*4]
		if skip := left % 8; skip != 0 {
			target = target[copy(target, halftonePixels[row[0]][skip*4:]):]
			row = row[1:]
		}
		for len(target) >= 32 {
			copy(target[:32], halftonePixels[row[0]][:])
			row, target = row[1:], target[32:]
		}
		if len(target) > 0 {
			copy(target, halftonePixels[row[0]][:])
		}
	}
}

var grayPixels = [16]uint32{
	0xff000000, 0xff101010, 0xff202020, 0xff303030,
	0xff404040, 0xff505050, 0xff606060, 0xff707070,
	0xff808080, 0xff909090, 0xffa0a0a0, 0xffb0b0b0,
	0xffc0c0c0, 0xffd0d0d0, 0xffe0e0e0, 0xffffffff,
}

var grayPixelPairs = func() [256]uint64 {
	var table [256]uint64
	for value := range table {
		table[value] = uint64(grayPixels[value>>4]) | uint64(grayPixels[value&0x0f])<<32
	}
	return table
}()

func blitGray(framebuffer *bgra.Image, x, y, width, height int, data []byte, rowBytes int) {
	clipped := image.Rect(x, y, x+width, y+height).Intersect(framebuffer.Bounds())
	if clipped.Empty() {
		return
	}
	left := clipped.Min.X - x
	for line := clipped.Min.Y; line < clipped.Max.Y; line++ {
		row := data[(line-y)*rowBytes+left/2:]
		target := framebuffer.Pix[framebuffer.Offset(clipped.Min.X, line):][:clipped.Dx()*4]
		if left%2 != 0 {
			binary.LittleEndian.PutUint32(target, grayPixels[row[0]&0x0f])
			row, target = row[1:], target[4:]
		}
		for len(target) >= 8 {
			binary.LittleEndian.PutUint64(target, grayPixelPairs[row[0]])
			row, target = row[1:], target[8:]
		}
		if len(target) > 0 {
			binary.LittleEndian.PutUint32(target, grayPixels[row[0]>>4])
		}
	}
}

func rgb555ToBGRA(value uint32) uint32 {
	channels := (value&0x7c00)<<9 | (value&0x03e0)<<6 | (value&0x001f)<<3
	return 0xff000000 | channels | (channels>>5)&0x070707
}

// Two 256-entry tables (2 KiB total, L1-resident) split big-endian RGB555
// expansion across high and low bytes with disjoint output bit positions:
// rgb555Hi[b0] | rgb555Lo[b1] == rgb555ToBGRA(uint32(b0)<<8 | uint32(b1)).
var rgb555Hi, rgb555Lo = func() (hi, lo [256]uint32) {
	for b := range 256 {
		hi[b] = rgb555ToBGRA(uint32(b) << 8)
		lo[b] = rgb555ToBGRA(uint32(b)) & 0x00ffffff
	}
	return hi, lo
}()

func blitThousands(framebuffer *bgra.Image, x, y, width, height int, data []byte) {
	clipped := image.Rect(x, y, x+width, y+height).Intersect(framebuffer.Bounds())
	for line := clipped.Min.Y; line < clipped.Max.Y; line++ {
		row := data[((line-y)*width+clipped.Min.X-x)*2:][:clipped.Dx()*2]
		target := framebuffer.Pix[framebuffer.Offset(clipped.Min.X, line):][:clipped.Dx()*4]
		for len(row) >= 8 {
			_ = row[7]
			_ = target[15]
			p0 := rgb555Hi[row[0]] | rgb555Lo[row[1]]
			p1 := rgb555Hi[row[2]] | rgb555Lo[row[3]]
			p2 := rgb555Hi[row[4]] | rgb555Lo[row[5]]
			p3 := rgb555Hi[row[6]] | rgb555Lo[row[7]]
			binary.LittleEndian.PutUint64(target, uint64(p0)|uint64(p1)<<32)
			binary.LittleEndian.PutUint64(target[8:], uint64(p2)|uint64(p3)<<32)
			row, target = row[8:], target[16:]
		}
		for len(row) >= 2 {
			binary.LittleEndian.PutUint32(target, rgb555Hi[row[0]]|rgb555Lo[row[1]])
			row, target = row[2:], target[4:]
		}
	}
}

const (
	hextileRaw                 = 1
	hextileBackgroundSpecified = 2
	hextileForegroundSpecified = 4
	hextileAnySubrects         = 8
	hextileSubrectsColoured    = 16
)

func (d *decoders) decodeHextile(input *stream, framebuffer *bgra.Image, x, y, width, height int) error {
	var background, foreground uint32
	for tileY := y; tileY < y+height; tileY += 16 {
		tileHeight := min(16, y+height-tileY)
		for tileX := x; tileX < x+width; tileX += 16 {
			tileWidth := min(16, x+width-tileX)
			subencoding, err := input.u8()
			if err != nil {
				return err
			}
			if subencoding&hextileRaw != 0 {
				if cap(d.tile) < 16*16*4 {
					d.tile = make([]byte, 64*64*4)
				}
				pixels := d.tile[:tileWidth*tileHeight*4]
				err = input.readFull(pixels)
				if err != nil {
					return err
				}
				blitPixels(framebuffer, tileX, tileY, tileWidth, tileHeight, pixels)
				continue
			}
			if subencoding&hextileBackgroundSpecified != 0 {
				background, err = input.u32()
				if err != nil {
					return err
				}
				background = pixelFromWire(background)
			}
			framebuffer.Fill(image.Rect(tileX, tileY, tileX+tileWidth, tileY+tileHeight), background)
			if subencoding&hextileForegroundSpecified != 0 {
				foreground, err = input.u32()
				if err != nil {
					return err
				}
				foreground = pixelFromWire(foreground)
			}
			if subencoding&hextileAnySubrects == 0 {
				continue
			}
			count, err := input.u8()
			if err != nil {
				return err
			}
			coloured := subencoding&hextileSubrectsColoured != 0
			for i := 0; i < int(count); i++ {
				color := foreground
				if coloured {
					color, err = input.u32()
					if err != nil {
						return err
					}
					color = pixelFromWire(color)
				}
				var geometry uint16
				geometry, err = input.u16()
				if err != nil {
					return err
				}
				subX, subY := int(geometry>>12), int(geometry>>8&0x0f)
				subWidth, subHeight := int(geometry>>4&0x0f)+1, int(geometry&0x0f)+1
				framebuffer.Fill(image.Rectangle{Min: image.Pt(tileX+subX, tileY+subY), Max: image.Pt(tileX+min(subX+subWidth, tileWidth), tileY+min(subY+subHeight, tileHeight))}, color)
			}
		}
	}
	return nil
}

func pixelFromWire(value uint32) uint32 {
	return (value>>24 | value>>8&0xff00 | value<<8&0xff0000) | 0xff000000
}

func (d *decoders) decodeZRLE(framebuffer *bgra.Image, x, y, width, height int, data []byte) error {
	position := 0
	take := func(length int) ([]byte, error) {
		if position+length > len(data) {
			return nil, E.New("rfb: ZRLE data ends inside a tile: ", length, " bytes needed at offset ", position, " of ", len(data))
		}
		value := data[position : position+length]
		position += length
		return value, nil
	}
	compactPixel := func() (uint32, error) {
		value, err := take(3)
		if err != nil {
			return 0, err
		}
		return 0xff000000 | uint32(value[2])<<16 | uint32(value[1])<<8 | uint32(value[0]), nil
	}
	var palette [128]uint32
	for tileY := y; tileY < y+height; tileY += 64 {
		tileHeight := min(64, y+height-tileY)
		for tileX := x; tileX < x+width; tileX += 64 {
			tileWidth := min(64, x+width-tileX)
			header, err := take(1)
			if err != nil {
				return err
			}
			subencoding := int(header[0])
			rle := subencoding&0x80 != 0
			paletteSize := subencoding & 0x7f
			for i := 0; i < paletteSize; i++ {
				palette[i], err = compactPixel()
				if err != nil {
					return err
				}
			}
			if !rle && paletteSize == 1 {
				framebuffer.Fill(image.Rect(tileX, tileY, tileX+tileWidth, tileY+tileHeight), palette[0])
				continue
			}
			count := tileWidth * tileHeight
			if cap(d.tile) < count*4 {
				d.tile = make([]byte, 64*64*4)
			}
			pixels := d.tile[:count*4]
			switch {
			case !rle && paletteSize == 0:
				raw, err := take(count * 3)
				if err != nil {
					return err
				}
				target := pixels
				for len(raw) >= 12 {
					_ = raw[11]
					_ = target[15]
					p0 := uint64(raw[0]) | uint64(raw[1])<<8 | uint64(raw[2])<<16 | 0xff<<24
					p1 := uint64(raw[3]) | uint64(raw[4])<<8 | uint64(raw[5])<<16 | 0xff<<24
					p2 := uint64(raw[6]) | uint64(raw[7])<<8 | uint64(raw[8])<<16 | 0xff<<24
					p3 := uint64(raw[9]) | uint64(raw[10])<<8 | uint64(raw[11])<<16 | 0xff<<24
					binary.LittleEndian.PutUint64(target, p0|p1<<32)
					binary.LittleEndian.PutUint64(target[8:], p2|p3<<32)
					raw, target = raw[12:], target[16:]
				}
				for len(raw) >= 3 {
					_ = target[3]
					target[0], target[1], target[2], target[3] = raw[0], raw[1], raw[2], 0xff
					raw, target = raw[3:], target[4:]
				}
			case !rle:
				if paletteSize > 16 {
					return E.New("rfb: ZRLE packed palette of ", paletteSize, " colours, want at most 16")
				}
				bitsPerIndex := 4
				if paletteSize <= 2 {
					bitsPerIndex = 1
				} else if paletteSize <= 4 {
					bitsPerIndex = 2
				}
				rowBytes := (tileWidth*bitsPerIndex + 7) / 8
				var packed []byte
				packed, err = take(rowBytes * tileHeight)
				if err != nil {
					return err
				}
				switch bitsPerIndex {
				case 1:
					p0, p1 := uint64(palette[0]), uint64(palette[1])
					pairs := [4]uint64{p0 | p0<<32, p0 | p1<<32, p1 | p0<<32, p1 | p1<<32}
					for line := 0; line < tileHeight; line++ {
						row := packed[line*rowBytes:][:rowBytes]
						target := pixels[line*tileWidth*4:][:tileWidth*4]
						for _, value := range row {
							if len(target) >= 32 {
								_ = target[31]
								binary.LittleEndian.PutUint64(target[0:], pairs[value>>6&3])
								binary.LittleEndian.PutUint64(target[8:], pairs[value>>4&3])
								binary.LittleEndian.PutUint64(target[16:], pairs[value>>2&3])
								binary.LittleEndian.PutUint64(target[24:], pairs[value&3])
								target = target[32:]
							} else {
								for shift := 7; len(target) >= 4; shift-- {
									binary.LittleEndian.PutUint32(target, palette[value>>shift&1])
									target = target[4:]
								}
							}
						}
					}
				case 2:
					for line := 0; line < tileHeight; line++ {
						row := packed[line*rowBytes:][:rowBytes]
						target := pixels[line*tileWidth*4:][:tileWidth*4]
						for _, value := range row {
							if len(target) >= 16 {
								_ = target[15]
								binary.LittleEndian.PutUint64(target[0:], uint64(palette[value>>6&3])|uint64(palette[value>>4&3])<<32)
								binary.LittleEndian.PutUint64(target[8:], uint64(palette[value>>2&3])|uint64(palette[value&3])<<32)
								target = target[16:]
							} else {
								for shift := 6; len(target) >= 4; shift -= 2 {
									binary.LittleEndian.PutUint32(target, palette[value>>shift&3])
									target = target[4:]
								}
							}
						}
					}
				default:
					for line := 0; line < tileHeight; line++ {
						row := packed[line*rowBytes:][:rowBytes]
						target := pixels[line*tileWidth*4:][:tileWidth*4]
						for _, value := range row {
							if len(target) >= 8 {
								binary.LittleEndian.PutUint64(target, uint64(palette[value>>4])|uint64(palette[value&0x0f])<<32)
								target = target[8:]
							} else if len(target) >= 4 {
								binary.LittleEndian.PutUint32(target, palette[value>>4])
								target = target[4:]
							}
						}
					}
				}
			default:
				filled := 0
				for filled < count {
					var pixel uint32
					run := 1
					if paletteSize == 0 {
						pixel, err = compactPixel()
						if err != nil {
							return err
						}
						run, err = zrleRunLength(take)
						if err != nil {
							return err
						}
					} else {
						var indexByte []byte
						indexByte, err = take(1)
						if err != nil {
							return err
						}
						index := int(indexByte[0] & 0x7f)
						if index >= paletteSize {
							return E.New("rfb: ZRLE palette index ", index, " is outside a palette of ", paletteSize)
						}
						pixel = palette[index]
						if indexByte[0]&0x80 != 0 {
							run, err = zrleRunLength(take)
							if err != nil {
								return err
							}
						}
					}
					if filled+run > count {
						return E.New("rfb: ZRLE run of ", run, " pixels at pixel ", filled, " passes the ", count, "-pixel tile")
					}
					end := filled + run
					if run >= 4 {
						pair := uint64(pixel) | uint64(pixel)<<32
						i := filled
						for ; i+2 <= end; i += 2 {
							binary.LittleEndian.PutUint64(pixels[i*4:], pair)
						}
						if i < end {
							binary.LittleEndian.PutUint32(pixels[i*4:], pixel)
						}
					} else {
						for i := filled; i < end; i++ {
							binary.LittleEndian.PutUint32(pixels[i*4:], pixel)
						}
					}
					filled = end
				}
			}
			blitPixelsWithAlpha(framebuffer, tileX, tileY, tileWidth, tileHeight, pixels)
		}
	}
	if position != len(data) {
		return E.New("rfb: ", len(data)-position, " bytes left after the ZRLE tiles")
	}
	return nil
}

func zrleRunLength(take func(int) ([]byte, error)) (int, error) {
	run := 1
	for {
		value, err := take(1)
		if err != nil {
			return 0, err
		}
		run += int(value[0])
		if value[0] != 255 {
			return run, nil
		}
		if run > 64*64 {
			return 0, E.New("rfb: ZRLE run of at least ", run, " pixels passes a 64x64 tile")
		}
	}
}

func blitPixelsWithAlpha(framebuffer *bgra.Image, x, y, width, height int, data []byte) {
	clipped := image.Rect(x, y, x+width, y+height).Intersect(framebuffer.Bounds())
	clippedX, clippedY, clippedWidth, clippedHeight := clipped.Min.X, clipped.Min.Y, clipped.Dx(), clipped.Dy()
	for line := 0; line < clippedHeight; line++ {
		sourceOffset := ((clippedY-y+line)*width + clippedX - x) * 4
		targetOffset := (clippedY+line)*framebuffer.Stride + clippedX*4
		copy(framebuffer.Pix[targetOffset:targetOffset+clippedWidth*4], data[sourceOffset:sourceOffset+clippedWidth*4])
	}
}
