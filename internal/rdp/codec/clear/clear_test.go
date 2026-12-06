package clear

import (
	"encoding/binary"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestDecodeResidualAndRLEXRejectUint32Overflow(t *testing.T) {
	dst := bgra.New(16, 16)

	// Residual run with 32-bit length = 0xFFFFFFFF (must not wrap negative or panic).
	res := []byte{
		0x10, 0x20, 0x30, // BGR
		0xFF,       // 16-bit escape
		0xFF, 0xFF, // 32-bit escape
		0xFF, 0xFF, 0xFF, 0xFF, // 0xFFFFFFFF pixels
	}
	if err := decodeResidual(res, 16, 16, dst); err == nil {
		t.Fatal("decodeResidual(0xFFFFFFFF) succeeded, want error")
	}

	// RLEX segment with 32-bit length = 0xFFFFFFFF.
	rlex := []byte{
		1,                // paletteCount = 1
		0x11, 0x22, 0x33, // palette[0]
		0x00,       // stopIndex=0, suiteDepth=0
		0xFF,       // 16-bit escape
		0xFF, 0xFF, // 32-bit escape
		0xFF, 0xFF, 0xFF, 0xFF,
	}
	if err := decodeRLEX(rlex, 16, 16, dst); err == nil {
		t.Fatal("decodeRLEX(0xFFFFFFFF) succeeded, want error")
	}

	// Valid full Decode with 4x4 solid residual verifies happy path still works.
	d := NewDecoder()
	valid := []byte{0, 0} // flags=0, seq=0
	valid = binary.LittleEndian.AppendUint32(valid, 4) // residualByteCount = 4
	valid = binary.LittleEndian.AppendUint32(valid, 0) // bands
	valid = binary.LittleEndian.AppendUint32(valid, 0) // subcodec
	valid = append(valid, 0xAA, 0xBB, 0xCC, 16)        // 16 pixels of 0xFFCCBBAA
	small := bgra.New(4, 4)
	if err := d.Decode(valid, 4, 4, small); err != nil {
		t.Fatalf("valid Decode failed: %v", err)
	}
	if got := binary.LittleEndian.Uint32(small.Pix[:4]); got != 0xFFCCBBAA {
		t.Fatalf("pixel = %#08x, want 0xffccbbaa", got)
	}
}
