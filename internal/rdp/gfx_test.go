package rdp

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"image"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/rdp/codec/h264"
)

func TestGFXDirectAVCAndClippedSurfaceOverlay(t *testing.T) {
	if !h264.Available() {
		t.Skip("requires the platform AVC decoder")
	}
	const size = 64
	g := &graphics{framebuffer: bgra.New(size, size), inFrame: true}
	g.width.Store(size)
	g.height.Store(size)
	main := &gfxSurface{image: bgra.New(size, size), format: gfxXRGB}
	reference := &gfxSurface{image: bgra.New(size, size), format: gfxXRGB}
	overlay := &gfxSurface{image: bgra.New(16, 16), format: gfxXRGB}
	p := &rdpgfx{g: g, surfaces: map[uint16]*gfxSurface{1: main, 2: reference, 3: overlay}, memory: gfxBudget{limit: 64 << 20}}
	defer main.close()
	defer reference.close()

	mapSurface := func(id uint16, at image.Point) {
		t.Helper()
		body := binary.LittleEndian.AppendUint32(nil, uint32(id))
		body = binary.LittleEndian.AppendUint32(body, uint32(at.X))
		body = binary.LittleEndian.AppendUint32(body, uint32(at.Y))
		if err := p.process(gfxMapSurfaceToOutput, &reader{data: body}); err != nil {
			t.Fatal(err)
		}
	}
	// A 64x64 H.264 IDR generated with x264 from a solid red image.
	annexB, err := base64.StdEncoding.DecodeString("AAAAAWdCwAraEJsBEAAAAwAQAAADACjxImoAAAABaM4PyAAAAWWIhDoRigACGPHAAED2OAAIeUnJyddddddddddddeA=")
	if err != nil {
		t.Fatal(err)
	}
	appendRect := func(b []byte, r image.Rectangle) []byte {
		for _, value := range []int{r.Min.X, r.Min.Y, r.Max.X, r.Max.Y} {
			b = binary.LittleEndian.AppendUint16(b, uint16(value))
		}
		return b
	}
	decode := func(id uint16, rect image.Rectangle) {
		t.Helper()
		bitmap := appendRect(binary.LittleEndian.AppendUint32(nil, 1), rect)
		bitmap = append(append(bitmap, 0, 0), annexB...)
		body := binary.LittleEndian.AppendUint16(nil, id)
		body = binary.LittleEndian.AppendUint16(body, gfxCodecAVC420)
		body = appendRect(append(body, gfxXRGB), main.image.Bounds())
		body = binary.LittleEndian.AppendUint32(body, uint32(len(bitmap)))
		if err := p.wireToSurface(gfxWireToSurface1, &reader{data: append(body, bitmap...)}); err != nil {
			t.Fatal(err)
		}
	}

	mapSurface(1, image.Point{})
	if g.framebufferSurface != main {
		t.Fatal("mapping a matching desktop surface did not enable direct decode")
	}
	g.dirty = image.Rectangle{}
	dirty := image.Rect(5, 7, 29, 31)
	decode(1, dirty)
	decode(2, dirty)
	if g.dirty != dirty || g.surfaceDirty != dirty {
		t.Fatalf("dirty rectangles = %v / %v, want %v", g.dirty, g.surfaceDirty, dirty)
	}
	if !bytes.Equal(g.framebuffer.Pix, reference.image.Pix) || bytes.Equal(main.image.Pix, reference.image.Pix) {
		t.Fatal("direct decode must match normal decode and leave the backing copy deferred")
	}

	overlay.image.Fill(overlay.image.Bounds(), 0xff123456)
	g.dirty = image.Rectangle{}
	mapSurface(3, image.Pt(58, 23))
	if g.framebufferSurface != nil || !bytes.Equal(main.image.Pix, reference.image.Pix) {
		t.Fatal("the main surface must be restored before drawing the overlay")
	}
	clipped := image.Rect(58, 23, size, 39)
	want := bgra.New(size, size)
	copy(want.Pix, reference.image.Pix)
	want.Fill(clipped, 0xff123456)
	if g.dirty != clipped || !bytes.Equal(g.framebuffer.Pix, want.Pix) {
		t.Fatalf("clipped overlay dirty rectangle = %v, want %v", g.dirty, clipped)
	}
	g.dirty = image.Rectangle{}
	decode(1, dirty)
	if g.dirty != dirty || !bytes.Equal(g.framebuffer.Pix, want.Pix) {
		t.Fatal("a later AVC update changed pixels outside its dirty rectangle")
	}

	mapSurface(1, image.Point{})
	decode(1, image.Rect(32, 32, 48, 48))
	previous := g.framebuffer
	padded := &bgra.Image{Pix: make([]byte, (size*4+8)*size), Width: size, Height: size, Stride: size*4 + 8}
	if err := g.attach(padded); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(previous.Pix, main.image.Pix) {
		t.Fatal("attaching a new framebuffer lost pixels from the directly decoded surface")
	}
	mapSurface(1, image.Point{})
	if g.framebufferSurface != nil {
		t.Fatal("different framebuffer and surface strides must use the copy path")
	}
}
