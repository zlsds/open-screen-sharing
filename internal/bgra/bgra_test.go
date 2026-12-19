package bgra

import (
	"encoding/binary"
	"image"
	"testing"
)

func TestFillClipsAndPreservesPadding(t *testing.T) {
	const stride = 7*4 + 5
	img := &Image{Pix: make([]byte, stride*5), Stride: stride, Width: 7, Height: 5}
	for i := range img.Pix {
		img.Pix[i] = 0xa5
	}
	img.Fill(image.Rect(-2, 1, 4, 4), 0x11223344)
	want := [4]byte{0x44, 0x33, 0x22, 0x11}
	for y := 0; y < img.Height; y++ {
		for x := 0; x < img.Width; x++ {
			got := img.Pix[y*stride+x*4 : y*stride+x*4+4]
			inside := y >= 1 && y < 4 && x < 4
			for i, b := range got {
				if inside && b != want[i] {
					t.Fatalf("pixel (%d,%d) = %x, want %x", x, y, got, want)
				}
				if !inside && b != 0xa5 {
					t.Fatalf("outside pixel (%d,%d) changed to %x", x, y, got)
				}
			}
		}
		for _, b := range img.Pix[y*stride+img.Width*4 : (y+1)*stride] {
			if b != 0xa5 {
				t.Fatalf("padding row %d changed", y)
			}
		}
	}
}

func TestFillExactPixelOutput(t *testing.T) {
	img := New(9, 3)
	img.Fill(image.Rect(2, 1, 8, 3), 0xdeadbeef)
	for y := 0; y < img.Height; y++ {
		for x := 0; x < img.Width; x++ {
			got := binary.LittleEndian.Uint32(img.Pix[img.Offset(x, y):])
			if (y >= 1 && x >= 2 && x < 8) != (got == 0xdeadbeef) {
				t.Fatalf("pixel (%d,%d) = %#x", x, y, got)
			}
		}
	}
}

func fillPixelLoop(img *Image, r image.Rectangle, pixel uint32) {
	r = r.Intersect(img.Bounds())
	if r.Empty() {
		return
	}
	for y := r.Min.Y; y < r.Max.Y; y++ {
		for x := r.Min.X; x < r.Max.X; x++ {
			binary.LittleEndian.PutUint32(img.Pix[img.Offset(x, y):], pixel)
		}
	}
}

func BenchmarkFill(b *testing.B) {
	bench := func(name string, fill func(*Image)) {
		b.Run(name, func(b *testing.B) {
			img := &Image{Pix: make([]byte, (1920*4+64)*1080), Stride: 1920*4 + 64, Width: 1920, Height: 1080}
			b.ReportAllocs()
			b.ResetTimer()
			for b.Loop() {
				fill(img)
			}
		})
	}
	bench("PixelLoop", func(img *Image) { fillPixelLoop(img, image.Rect(16, 16, 1904, 1064), 0x11223344) })
	bench("ImageFill", func(img *Image) { img.Fill(image.Rect(16, 16, 1904, 1064), 0x11223344) })
}
