package alpha

import (
	"encoding/binary"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestAlphaDecodeDimensionGuardsAndBounds(t *testing.T) {
	dst := bgra.New(4, 4)
	var header [4]byte
	binary.LittleEndian.PutUint16(header[0:2], signature)
	binary.LittleEndian.PutUint16(header[2:4], 0) // uncompressed

	// width == 0 or height == 0 must return error instead of dividing by zero.
	for _, dims := range [][2]int{{0, 4}, {4, 0}, {-1, 4}, {4, -1}} {
		if err := Decode(header[:], dims[0], dims[1], dst); err == nil {
			t.Fatalf("Decode(%dx%d) succeeded, want error", dims[0], dims[1])
		}
	}

	// Compressed 32-bit run length = 0xFFFFFFFF must not wrap negative or hang.
	var comp []byte
	comp = binary.LittleEndian.AppendUint16(comp, signature)
	comp = binary.LittleEndian.AppendUint16(comp, 1) // compressed
	comp = append(comp, 0x80, runLength16, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF)
	if err := Decode(comp, 4, 4, dst); err != nil {
		t.Fatalf("compressed 32-bit run Decode failed: %v", err)
	}
	if dst.Pix[3] != 0x80 || dst.Pix[len(dst.Pix)-1] != 0x80 {
		t.Fatalf("expected alpha 0x80 written across 4x4 image, got first=%#x last=%#x", dst.Pix[3], dst.Pix[len(dst.Pix)-1])
	}
}
