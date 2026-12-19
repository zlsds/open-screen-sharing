package libsharing

import (
	"bytes"
	"encoding/binary"
	"image"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/rdp"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
)

func TestPackDirtyRects(t *testing.T) {
	if got := packDirtyRects(nil, nil); got != nil {
		t.Fatalf("empty rects = %v, want nil", got)
	}
	if got := packDirtyRects(nil, []image.Rectangle{image.Rect(0, 0, 10, 10)}); got != nil {
		t.Fatalf("single rect = %v, want nil", got)
	}
	rects := []image.Rectangle{
		image.Rect(16, 2100, 32, 2132),
		image.Rect(3700, 0, 3820, 24),
	}
	buf := packDirtyRects(nil, rects)
	if len(buf) != 32 {
		t.Fatalf("len(buf) = %d, want 32", len(buf))
	}
	for i, want := range rects {
		off := i * 16
		x := int(int32(binary.LittleEndian.Uint32(buf[off:])))
		y := int(int32(binary.LittleEndian.Uint32(buf[off+4:])))
		w := int(int32(binary.LittleEndian.Uint32(buf[off+8:])))
		h := int(int32(binary.LittleEndian.Uint32(buf[off+12:])))
		if got := image.Rect(x, y, x+w, y+h); got != want {
			t.Fatalf("rect[%d] = %v, want %v", i, got, want)
		}
	}
	// Reuse backing buffer with 0 allocations.
	allocs := testing.AllocsPerRun(100, func() {
		buf = packDirtyRects(buf, rects)
	})
	if allocs != 0 {
		t.Fatalf("allocs = %v, want 0", allocs)
	}
}

type noopSessionHandler struct {
	SessionHandler
	dirtyLen   int
	updates    []FramebufferUpdate
	audioUnits int
	audioBytes int
}

func (h *noopSessionHandler) OnFramebufferUpdate(u FramebufferUpdate) {
	h.dirtyLen = len(u.DirtyRects)
	h.updates = append(h.updates, u)
}

func (h *noopSessionHandler) OnAudioFormat(AudioFormat) {}

func (h *noopSessionHandler) OnAudioPacket(packet AudioPacket) {
	h.audioUnits++
	h.audioBytes += len(packet.Data)
}

func TestSessionEventsDirtySnapshotAndAudioZeroAlloc(t *testing.T) {
	h := &noopSessionHandler{}
	sess := &Session{handler: h}
	rects1 := []image.Rectangle{
		image.Rect(16, 2100, 32, 2132),
		image.Rect(3700, 0, 3820, 24),
	}
	rects2 := []image.Rectangle{
		image.Rect(100, 200, 140, 260),
		image.Rect(500, 600, 580, 640),
	}
	want1 := packDirtyRects(nil, rects1)
	want2 := packDirtyRects(nil, rects2)

	// RFB sessionEvents must deliver independent FramebufferUpdate snapshots
	// whose DirtyRects slices do not alias across consecutive callbacks.
	rfbEv := &sessionEvents{session: sess}
	rfbEv.FramebufferUpdated(rfb.Update{
		Dirty:      rfb.Rectangle{X: 16, Y: 0, Width: 3804, Height: 2132},
		DirtyRects: rects1,
	})
	rfbEv.FramebufferUpdated(rfb.Update{
		Dirty:      rfb.Rectangle{X: 100, Y: 200, Width: 480, Height: 440},
		DirtyRects: rects2,
	})
	if len(h.updates) != 2 {
		t.Fatalf("rfb updates len = %d, want 2", len(h.updates))
	}
	u1, u2 := h.updates[0], h.updates[1]
	if u1.X != 16 || u1.Width != 3804 || u2.X != 100 || u2.Width != 480 {
		t.Fatalf("rfb snapshots mutated: u1=%+v u2=%+v", u1, u2)
	}
	if !bytes.Equal(u1.DirtyRects, want1) || !bytes.Equal(u2.DirtyRects, want2) {
		t.Fatalf("rfb DirtyRects corrupted: got1=%x want1=%x got2=%x want2=%x", u1.DirtyRects, want1, u2.DirtyRects, want2)
	}
	if &u1.DirtyRects[0] == &u2.DirtyRects[0] {
		t.Fatal("rfb DirtyRects backing arrays alias across consecutive callbacks")
	}

	// RDP rdpSessionEvents must likewise deliver independent snapshots.
	h.updates = nil
	rdpEv := &rdpSessionEvents{session: sess}
	rdpEv.FramebufferUpdated(rdp.Update{
		Rectangle:  image.Rect(16, 0, 3820, 2132),
		DirtyRects: rects1,
	})
	rdpEv.FramebufferUpdated(rdp.Update{
		Rectangle:  image.Rect(100, 200, 580, 640),
		DirtyRects: rects2,
	})
	if len(h.updates) != 2 {
		t.Fatalf("rdp updates len = %d, want 2", len(h.updates))
	}
	r1, r2 := h.updates[0], h.updates[1]
	if r1.X != 16 || r1.Width != 3804 || r2.X != 100 || r2.Width != 480 {
		t.Fatalf("rdp snapshots mutated: r1=%+v r2=%+v", r1, r2)
	}
	if !bytes.Equal(r1.DirtyRects, want1) || !bytes.Equal(r2.DirtyRects, want2) {
		t.Fatalf("rdp DirtyRects corrupted: got1=%x want1=%x got2=%x want2=%x", r1.DirtyRects, want1, r2.DirtyRects, want2)
	}
	if &r1.DirtyRects[0] == &r2.DirtyRects[0] {
		t.Fatal("rdp DirtyRects backing arrays alias across consecutive callbacks")
	}

	// AudioPacketReceived before AudioFormatChanged must safely no-op (no div-by-zero).
	rdpEv.AudioPacketReceived([]byte{1, 2, 3, 4}, 0)
	if h.audioUnits != 0 {
		t.Fatalf("audioUnits before format = %d, want 0", h.audioUnits)
	}

	// RDP audio hot path: 0 allocs after warmup and no backing-array drift.
	rdpEv.AudioFormatChanged(rdp.AudioFormat{SampleRate: 48000, Channels: 2, BitsPerSample: 16})
	pcm := make([]byte, 1920) // 10ms stereo 48kHz = 480 frames * 4 bytes
	rdpEv.AudioPacketReceived(pcm, 0)
	origCap := cap(rdpEv.audioPending)
	ts := uint64(480)
	if allocs := testing.AllocsPerRun(100, func() {
		rdpEv.AudioPacketReceived(pcm, ts)
		ts += 480
	}); allocs != 0 {
		t.Fatalf("rdp AudioPacketReceived allocs = %v, want 0", allocs)
	}
	if cap(rdpEv.audioPending) != origCap {
		t.Fatalf("audioPending cap drifted from %d to %d", origCap, cap(rdpEv.audioPending))
	}
}

func BenchmarkSessionEventsDirtySnapshot(b *testing.B) {
	h := &noopSessionHandler{}
	sess := &Session{handler: h}
	rfbEv := &sessionEvents{session: sess}
	update := rfb.Update{
		Dirty: rfb.Rectangle{X: 16, Y: 0, Width: 3804, Height: 2132},
		DirtyRects: []image.Rectangle{
			image.Rect(16, 2100, 32, 2132),
			image.Rect(3700, 0, 3820, 24),
		},
	}
	rfbEv.FramebufferUpdated(update)
	b.ReportAllocs()
	for b.Loop() {
		h.updates = h.updates[:0]
		rfbEv.FramebufferUpdated(update)
	}
}

func BenchmarkRDPSessionEventsAudioZeroAlloc(b *testing.B) {
	h := &noopSessionHandler{}
	sess := &Session{handler: h}
	rdpEv := &rdpSessionEvents{session: sess}
	rdpEv.AudioFormatChanged(rdp.AudioFormat{SampleRate: 48000, Channels: 2, BitsPerSample: 16})
	pcm := make([]byte, 1920)
	var ts uint64
	rdpEv.AudioPacketReceived(pcm, ts)
	b.ReportAllocs()
	for b.Loop() {
		ts += 480
		rdpEv.AudioPacketReceived(pcm, ts)
	}
}

func BenchmarkPackDirtyRects(b *testing.B) {
	rects := []image.Rectangle{image.Rect(0, 0, 100, 100), image.Rect(200, 300, 400, 500), image.Rect(800, 900, 1200, 1300)}
	b.Run("BaselineNilBuffer", func(b *testing.B) {
		b.ReportAllocs()
		for b.Loop() {
			_ = packDirtyRects(nil, rects)
		}
	})
	b.Run("ReusedBuffer", func(b *testing.B) {
		var buf []byte
		b.ReportAllocs()
		for b.Loop() {
			buf = packDirtyRects(buf, rects)
		}
		_ = buf
	})
}
