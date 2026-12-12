package rfx

import (
	"encoding/binary"
	"image"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
)

func TestWriteTileBCEAndAccuracy(t *testing.T) {
	dst := bgra.New(tileSize, tileSize)
	var s scratch
	// Mid-gray: Y=0, Cb=0, Cr=0 -> (0+4096)<<16 >> 21 = 128.
	writeTile(dst, &s, image.Point{}, image.Rect(0, 0, tileSize, tileSize))
	if got := binary.LittleEndian.Uint32(dst.Pix[:4]); got != 0xFF808080 {
		t.Fatalf("writeTile gray pixel = %#08x, want 0xff808080", got)
	}
}
