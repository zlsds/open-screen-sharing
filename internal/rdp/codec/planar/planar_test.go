package planar

import (
	"encoding/binary"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestPlanarWriteRGBAndYCoCg(t *testing.T) {
	var d Decoder
	const w, h = 8, 4
	dst := bgra.New(w, h)

	// Uncompressed RGB (cll=0, no alpha, raw).
	src := []byte{formatHeaderNA}
	for range 3 { // R, G, B planes
		for i := range w * h {
			src = append(src, byte(i+10))
		}
	}
	if err := d.Decode(src, w, h, false, dst); err != nil {
		t.Fatalf("planar RGB Decode failed: %v", err)
	}
	if got := binary.LittleEndian.Uint32(dst.Pix[:4]); got != 0xFF0A0A0A {
		t.Fatalf("RGB pixel 0 = %#08x, want 0xff0a0a0a", got)
	}

	// Subsampled YCoCg (cll=1, CS=1, NA=1, raw).
	src2 := []byte{formatHeaderNA | formatHeaderCS | 1}
	src2 = append(src2, make([]byte, w*h)...)         // Y=0 -> all 0x80 below
	for i := range w * h {
		src2[1+i] = 128
	}
	cw, ch := (w+1)/2, (h+1)/2
	src2 = append(src2, make([]byte, cw*ch)...) // Co=0
	src2 = append(src2, make([]byte, cw*ch)...) // Cg=0
	if err := d.Decode(src2, w, h, false, dst); err != nil {
		t.Fatalf("planar YCoCg Decode failed: %v", err)
	}
	if got := binary.LittleEndian.Uint32(dst.Pix[:4]); got != 0xFF808080 {
		t.Fatalf("YCoCg pixel 0 = %#08x, want 0xff808080", got)
	}
}
