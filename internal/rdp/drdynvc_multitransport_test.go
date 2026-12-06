package rdp

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"image"
	"io"
	"log/slog"
	"net"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
	"github.com/sagernet/sing/common/buf"
)

func TestDrdynvcRespondNilSendGuard(t *testing.T) {
	d := &drdynvc{logger: slog.New(slog.DiscardHandler)}
	if err := d.respond(false, []byte{1}); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("respond(false) with nil send = %v, want net.ErrClosed", err)
	}
	if err := d.respond(true, []byte{1}); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("respond(true) with nil tunnel = %v, want net.ErrClosed", err)
	}
}

func TestMultitransportTeardownAndDuplicateSwap(t *testing.T) {
	// Verify closing prior tunnel via c.tunnel.Swap does not fail session and drains queued payloads cleanly.
	ctx, cancel := context.WithCancel(context.Background())
	c := &Client{
		ctx:    ctx,
		logger: slog.New(slog.DiscardHandler),
		dynamic: &drdynvc{
			logger:   slog.New(slog.DiscardHandler),
			switched: make(chan struct{}),
		},
	}

	p1Client, p1Server := net.Pipe()
	defer p1Server.Close()
	p2Client, p2Server := net.Pipe()
	defer p2Server.Close()

	t1 := &tunnel{conn: tls.Client(p1Client, &tls.Config{InsecureSkipVerify: true})}
	t2 := &tunnel{conn: tls.Client(p2Client, &tls.Config{InsecureSkipVerify: true})}
	c.tunnel.Store(t1)

	// Simulate duplicate tunnel replacement closing previous tunnel.
	prev := c.tunnel.Swap(t2)
	if prev != t1 {
		t.Fatalf("expected previous tunnel t1, got %v", prev)
	}
	_ = prev.conn.Close()

	// Verify readTunnel on replaced t1 exits cleanly and its buffer is cleaned up.
	payloads := make(chan tunnelPayload, 2)
	b := buf.Get(64)
	payloads <- tunnelPayload{data: b[:8], buffer: b}
	readDone := make(chan error, 1)
	go func() {
		defer close(payloads)
		readDone <- c.readTunnel(t1, payloads)
	}()
	select {
	case err := <-readDone:
		if err == nil {
			t.Fatal("expected readTunnel on closed replaced tunnel to return error")
		}
	case <-time.After(time.Second):
		t.Fatal("readTunnel did not exit when replaced tunnel was closed")
	}
	drained := 0
	for p := range payloads {
		_ = buf.Put(p.buffer)
		drained++
	}
	if drained != 1 {
		t.Fatalf("drained %d payloads, want 1", drained)
	}
	_ = t2.conn.Close()
	cancel()
}

func TestReplacedTunnelDelayedCloseDoesNotAbortNewSession(t *testing.T) {
	origTimeout := tunnelCloseTimeout
	tunnelCloseTimeout = 30 * time.Millisecond
	t.Cleanup(func() { tunnelCloseTimeout = origTimeout })

	tcpClient, tcpServer := net.Pipe()
	defer tcpClient.Close()
	defer tcpServer.Close()

	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)

	switched := make(chan struct{})
	close(switched)
	c := &Client{
		ctx:       ctx,
		cancel:    cancel,
		logger:    slog.New(slog.DiscardHandler),
		outbox:    outbox.New(),
		transport: &transport{tcp: tcpClient},
		dynamic: &drdynvc{
			logger:   slog.New(slog.DiscardHandler),
			switched: switched,
		},
	}

	p1Client, p1Server := net.Pipe()
	defer p1Client.Close()
	defer p1Server.Close()
	p2Client, p2Server := net.Pipe()
	defer p2Client.Close()
	defer p2Server.Close()

	t1 := &tunnel{conn: tls.Client(p1Client, &tls.Config{InsecureSkipVerify: true})}
	t2 := &tunnel{conn: tls.Client(p2Client, &tls.Config{InsecureSkipVerify: true})}

	if prev := c.installTunnel(t1); prev != nil {
		t.Fatalf("first installTunnel prev = %v, want nil", prev)
	}

	// Start t1's delayed close failure while t1 is still active; it enters the
	// tunnelCloseTimeout wait before checking ownership again.
	failDone := make(chan struct{})
	go func() {
		defer close(failDone)
		c.failTunnel(t1, io.EOF)
	}()

	// Replace t1 with t2 while t1's failTunnel is sleeping in tunnelCloseTimeout.
	time.Sleep(5 * time.Millisecond)
	if prev := c.installTunnel(t2); prev != t1 {
		t.Fatalf("second installTunnel prev = %v, want t1", prev)
	}

	select {
	case <-failDone:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for replaced tunnel failTunnel to return")
	}

	// Replaced t1 must NOT have aborted the new session on t2.
	if err := c.ctx.Err(); err != nil {
		t.Fatalf("replaced tunnel aborted active session: ctx.Err() = %v", err)
	}
	c.lifecycle.Lock()
	tunnelErr := c.tunnelErr
	c.lifecycle.Unlock()
	if tunnelErr != nil {
		t.Fatalf("replaced tunnel recorded tunnelErr = %v, want nil", tunnelErr)
	}
	if got := c.tunnel.Load(); got != t2 {
		t.Fatalf("active tunnel = %v, want t2", got)
	}

	// A stale payload from retired t1 must be dropped without touching c.dynamic.process.
	b := buf.Get(16)
	owned, err := c.processTunnelPayload(t1, tunnelPayload{data: b[:0], buffer: b})
	if owned || err != nil {
		t.Fatalf("processTunnelPayload on retired t1 = (owned=%v, err=%v), want (false, nil)", owned, err)
	}

	// Active t2 failing with EOF MUST still abort the session after tunnelCloseTimeout.
	c.failTunnel(t2, io.EOF)
	if c.ctx.Err() == nil {
		t.Fatal("active tunnel failTunnel did not abort session")
	}
	if got := c.tunnel.Load(); got != nil {
		t.Fatalf("after active tunnel failTunnel, c.tunnel = %v, want nil", got)
	}
}

func TestGFXUpdatedBatchAndUnsignedBounds(t *testing.T) {
	events := &dirtyTestEvents{}
	fb := bgra.New(128, 128)
	g := &graphics{
		events:      events,
		framebuffer: fb,
	}
	g.width.Store(128)
	g.height.Store(128)
	s := &gfxSurface{image: bgra.New(128, 128), format: gfxXRGB, mapped: true}
	s.image.Fill(image.Rect(0, 0, 16, 16), 0xFF112233)
	s.image.Fill(image.Rect(100, 100, 116, 116), 0xFF445566)
	p := &rdpgfx{g: g, surfaces: map[uint16]*gfxSurface{1: s}}

	// updatedBatch outside frame should batch multiple rects into a single FramebufferUpdated callback.
	p.updatedBatch(s, []image.Rectangle{image.Rect(0, 0, 16, 16), image.Rect(100, 100, 116, 116)}, image.Point{}, false)
	if len(events.updates) != 1 {
		t.Fatalf("updatedBatch emitted %d updates, want 1", len(events.updates))
	}
	if len(events.updates[0].DirtyRects) != 2 {
		t.Fatalf("len(DirtyRects) = %d, want 2", len(events.updates[0].DirtyRects))
	}
	if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(4, 4):]); got != 0xFF112233 {
		t.Fatalf("pixel (4,4) = %#08x, want 0xff112233", got)
	}
	if got := binary.LittleEndian.Uint32(fb.Pix[fb.Offset(104, 104):]); got != 0xFF445566 {
		t.Fatalf("pixel (104,104) = %#08x, want 0xff445566", got)
	}

	// Unsigned u32 bounds checks: 0xFFFFFFFF must be rejected cleanly without panicking.
	// 1. gfxMapSurfaceToOutput
	mapBody := binary.LittleEndian.AppendUint16(nil, 1)
	mapBody = append(mapBody, 0, 0)
	mapBody = binary.LittleEndian.AppendUint32(mapBody, 0xFFFFFFFF)
	mapBody = binary.LittleEndian.AppendUint32(mapBody, 0)
	if err := p.process(gfxMapSurfaceToOutput, &reader{data: mapBody}); err == nil {
		t.Fatal("gfxMapSurfaceToOutput(0xFFFFFFFF) succeeded, want error")
	}

	// 2. wireToSurface with 0xFFFFFFFF data length
	wBody := binary.LittleEndian.AppendUint16(nil, 1)
	wBody = binary.LittleEndian.AppendUint16(wBody, gfxCodecUncompressed)
	wBody = append(wBody, gfxXRGB)
	wBody = binary.LittleEndian.AppendUint16(wBody, 0)
	wBody = binary.LittleEndian.AppendUint16(wBody, 0)
	wBody = binary.LittleEndian.AppendUint16(wBody, 16)
	wBody = binary.LittleEndian.AppendUint16(wBody, 16)
	wBody = binary.LittleEndian.AppendUint32(wBody, 0xFFFFFFFF)
	if err := p.wireToSurface(gfxWireToSurface1, &reader{data: wBody}); err == nil {
		t.Fatal("wireToSurface(0xFFFFFFFF) succeeded, want error")
	}

	// 3. processPaletteUpdate with 0xFFFFFFFF count
	palBody := append([]byte{0, 0}, 0xFF, 0xFF, 0xFF, 0xFF)
	if err := g.processPaletteUpdate(&reader{data: palBody}); err == nil {
		t.Fatal("processPaletteUpdate(0xFFFFFFFF) succeeded, want error")
	}

	// 4. processSurfaceBits with 0xFFFFFFFF length
	sb := make([]byte, 20)
	binary.LittleEndian.PutUint16(sb[4:6], 16)
	binary.LittleEndian.PutUint16(sb[6:8], 16)
	sb[8] = 32
	binary.LittleEndian.PutUint16(sb[12:14], 16)
	binary.LittleEndian.PutUint16(sb[14:16], 16)
	binary.LittleEndian.PutUint32(sb[16:20], 0xFFFFFFFF)
	if err := g.processSurfaceBits(&reader{data: sb}); err == nil {
		t.Fatal("processSurfaceBits(0xFFFFFFFF) succeeded, want error")
	}
}

type noopAudioEvents struct {
	Events
	bytes int
}

func (e *noopAudioEvents) AudioFormatChanged(AudioFormat) {}
func (e *noopAudioEvents) AudioPacketReceived(data []byte, _ uint64) {
	e.bytes += len(data)
}

func TestAudioChannelScratchPCMReuse(t *testing.T) {
	ev := &noopAudioEvents{}
	ch := &audioChannel{
		events: ev,
		send:   func([]byte) error { return nil },
		formats: []AudioFormat{
			{Channels: 2, SampleRate: 48000, BitsPerSample: 16},
		},
	}
	// Build a Wave2 PDU carrying 1920 bytes of PCM (10ms stereo 48kHz).
	bodySize := audioWave2HeaderLength + 1920
	wave2 := make([]byte, 4+bodySize)
	wave2[0] = audioWave2
	binary.LittleEndian.PutUint16(wave2[2:4], uint16(bodySize))
	// Warm up scratch buffer.
	if err := ch.OnData(wave2); err != nil {
		t.Fatal(err)
	}
	ptrBefore := &ch.pcm[0]
	if err := ch.OnData(wave2); err != nil {
		t.Fatal(err)
	}
	if &ch.pcm[0] != ptrBefore {
		t.Fatal("audioChannel reallocated scratch pcm buffer instead of reusing it")
	}
	if ev.bytes != 3840 {
		t.Fatalf("delivered %d PCM bytes, want 3840", ev.bytes)
	}
}
