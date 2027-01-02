package rfb

import (
	"bytes"
	"github.com/klauspost/compress/flate"
	"encoding/hex"
	"errors"
	"io"
	"slices"

	E "github.com/sagernet/sing/common/exceptions"
)

const zlibWindow = 32 * 1024

type zlibStream struct {
	started  bool
	inflater io.ReadCloser
	history  []byte
	output   []byte
	input    bytes.Reader
}

func (z *zlibStream) trim(retain int) {
	if retain < maximumRetainedBuffer {
		retain = maximumRetainedBuffer
	}
	if cap(z.output) > retain {
		z.output = nil
	}
}

func (z *zlibStream) inflate(compressed []byte, limit int) ([]byte, error) {
	return z.inflateRetained(compressed, limit, 0)
}

func (z *zlibStream) inflateRetained(compressed []byte, limit int, retain int) ([]byte, error) {
	if !z.started {
		if len(compressed) < 2 {
			return nil, E.New("rfb: zlib stream of ", len(compressed), " bytes has no header")
		}
		header := uint16(compressed[0])<<8 | uint16(compressed[1])
		if compressed[0]&0x0f != 8 || header%31 != 0 || compressed[1]&0x20 != 0 {
			return nil, E.New("rfb: zlib stream header ", hex.EncodeToString(compressed[:2]))
		}
		compressed = compressed[2:]
		z.started = true
	}
	z.input.Reset(compressed)
	defer z.input.Reset(nil)
	if z.inflater == nil {
		z.inflater = flate.NewReaderDict(&z.input, z.history)
	} else {
		err := z.inflater.(flate.Resetter).Reset(&z.input, z.history)
		if err != nil {
			return nil, err
		}
	}
	z.output = z.output[:0]
	for {
		if len(z.output) == cap(z.output) {
			growth := min(limit+1-len(z.output), max(64*1024, len(z.output)))
			nextCap := len(z.output) + growth
			if nextCap >= limit+1 {
				grown := make([]byte, len(z.output), limit+1)
				copy(grown, z.output)
				z.output = grown
			} else if retain > len(z.output) && cap(z.output) < retain && nextCap > retain && retain <= limit+1 {
				// Step cleanly to the retention cap so common frames (e.g. 1080p ZRLE)
				// do not overshoot retain via slice doubling and thrash every frame.
				grown := make([]byte, len(z.output), retain)
				copy(grown, z.output)
				z.output = grown
			} else {
				z.output = slices.Grow(z.output, growth)
			}
		}
		n, err := z.inflater.Read(z.output[len(z.output):min(cap(z.output), limit+1)])
		z.output = z.output[:len(z.output)+n]
		if len(z.output) > limit {
			z.trim(maximumRetainedBuffer)
			return nil, E.New("rfb: rectangle inflates past ", limit, " bytes")
		}
		if err == nil {
			continue
		}
		if E.IsMulti(err, io.ErrUnexpectedEOF, io.EOF) && z.input.Len() == 0 {
			break
		}
		z.trim(maximumRetainedBuffer)
		return nil, err
	}
	if len(z.output) >= zlibWindow {
		z.history = append(z.history[:0], z.output[len(z.output)-zlibWindow:]...)
	} else {
		keep := min(len(z.history), zlibWindow-len(z.output))
		copy(z.history, z.history[len(z.history)-keep:])
		z.history = append(z.history[:keep], z.output...)
	}
	return z.output, nil
}

func inflateIndependent(compressed []byte, limit int) ([]byte, error) {
	if len(compressed) < 2 {
		return nil, E.New("zlib data of ", len(compressed), " bytes has no header")
	}
	inflater := flate.NewReader(bytes.NewReader(compressed[2:]))
	defer inflater.Close()
	var output bytes.Buffer
	_, err := io.Copy(&output, io.LimitReader(inflater, int64(limit)+1))
	if err != nil && !errors.Is(err, io.ErrUnexpectedEOF) {
		return nil, err
	}
	if output.Len() > limit {
		return nil, E.New("zlib data inflates past ", limit, " bytes")
	}
	return output.Bytes(), nil
}
