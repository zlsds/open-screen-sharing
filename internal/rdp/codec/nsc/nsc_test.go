package nsc

import (
	"encoding/binary"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestDecodeRejectsUint32LongRunOverflow(t *testing.T) {
	// 4x4 image -> plane size = 16 bytes.
	// Provide compressed luma plane with a long run declaring 0xFFFFFFFF bytes.
	plane := []byte{
		0x42, 0x42, // repeated value
		longRunMarker,
		0xFF, 0xFF, 0xFF, 0xFF, // 0xFFFFFFFF run length
	}
	header := make([]byte, headerSize)
	binary.LittleEndian.PutUint32(header[0:4], uint32(len(plane)))
	header[colorLossOffset] = 1
	header[subsamplingOffset] = 0
	src := append(header, plane...)

	var d Decoder
	dst := bgra.New(4, 4)
	if err := d.Decode(src, 4, 4, false, dst); err == nil {
		t.Fatal("nsc.Decode with 0xFFFFFFFF run succeeded, want error")
	}
}
