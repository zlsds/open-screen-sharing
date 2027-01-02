package libsharing

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"log/slog"
	"net"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

type stubSessionHandler struct {
	mu           sync.Mutex
	mediaStopped []struct {
		code    int32
		message string
	}
	mediaStoppedCh chan struct{}
	videoFormats   int
	videoUnits     int
	audioFormats   int
	audioUnits     int
}

func (h *stubSessionHandler) OnStateChanged(int32, int32, string)   {}
func (h *stubSessionHandler) OnServerInfo(ServerInfo)               {}
func (h *stubSessionHandler) OnServerCertificate(string)            {}
func (h *stubSessionHandler) OnFramebufferResize(int32, int32)      {}
func (h *stubSessionHandler) OnFramebufferUpdate(FramebufferUpdate) {}
func (h *stubSessionHandler) OnCursorImage(*CursorImage)            {}
func (h *stubSessionHandler) OnCursorPosition(int32, int32)         {}
func (h *stubSessionHandler) OnDisplays(DisplayList)                {}
func (h *stubSessionHandler) OnClipboard(Clipboard)                 {}
func (h *stubSessionHandler) OnClipboardProblem(int32, string)      {}
func (h *stubSessionHandler) OnBell()                               {}
func (h *stubSessionHandler) OnKeyboardSource(string, int64, bool)  {}
func (h *stubSessionHandler) OnStatus(int32)                        {}
func (h *stubSessionHandler) OnAppleStatus(int32, string)           {}
func (h *stubSessionHandler) OnPrompt(Prompt)                       {}
func (h *stubSessionHandler) OnVideoFormat(VideoFormat) {
	h.mu.Lock()
	h.videoFormats++
	h.mu.Unlock()
}
func (h *stubSessionHandler) OnVideoAccessUnit(VideoAccessUnit) {
	h.mu.Lock()
	h.videoUnits++
	h.mu.Unlock()
}
func (h *stubSessionHandler) OnAudioFormat(AudioFormat) {
	h.mu.Lock()
	h.audioFormats++
	h.mu.Unlock()
}
func (h *stubSessionHandler) OnAudioPacket(AudioPacket) {
	h.mu.Lock()
	h.audioUnits++
	h.mu.Unlock()
}
func (h *stubSessionHandler) OnMicrophoneOpened(AudioFormat)                      {}
func (h *stubSessionHandler) OnMicrophoneClosed()                                 {}
func (h *stubSessionHandler) OnFileTransferProgress(int64, int64, int64)          {}
func (h *stubSessionHandler) OnFileTransferFinished(int64, string, int32, string) {}
func (h *stubSessionHandler) OnDropDestination(int64, string)                     {}
func (h *stubSessionHandler) OnRemoteDrag(*RemoteDrag)                            {}
func (h *stubSessionHandler) OnDeviceInfo(string, string, string)                 {}

func (h *stubSessionHandler) OnMediaStopped(errorCode int32, message string) {
	h.mu.Lock()
	h.mediaStopped = append(h.mediaStopped, struct {
		code    int32
		message string
	}{code: errorCode, message: message})
	ch := h.mediaStoppedCh
	h.mu.Unlock()
	if ch != nil {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
}

func TestResolveOfferForProxyTunnel(t *testing.T) {
	const pixelFormats444 = int32(
		media.PixelFormat420FullRange |
			media.PixelFormat420VideoRange |
			media.PixelFormat444FullRange |
			media.PixelFormat444VideoRange,
	)

	makeOptions := func(autoSingleBand bool) *HighPerformanceOptions {
		options := NewHighPerformanceOptions()
		options.SupportedCodecs = DecoderCodecHEVC
		options.PixelFormats = pixelFormats444
		options.Audio = true
		options.Bands = 4
		options.VideoMode = VideoModeRemoteDesktop
		options.MaximumBitrate = 0
		options.ImmediatePlayout = true
		options.AutoSingleBandOnProxyTunnel = autoSingleBand
		options.SingleBandMaximumBitrate = 35_000_000
		options.SingleBandSupportedCodecs = DecoderCodecHEVC | DecoderCodecH264
		return options
	}

	t.Run("direct connection with auto single-band preserves 4 bands and 4:4:4", func(t *testing.T) {
		pending, err := pendingHighPerformanceOptions(makeOptions(true))
		if err != nil {
			t.Fatalf("pendingHighPerformanceOptions: %v", err)
		}
		offer := resolveOfferForProxyTunnel(pending, false)
		if offer.TilesPerFrame != 4 {
			t.Fatalf("TilesPerFrame = %d, want 4", offer.TilesPerFrame)
		}
		if offer.PixelFormats != media.PixelFormats(pixelFormats444) {
			t.Fatalf("PixelFormats = 0x%x, want 0x%x", offer.PixelFormats, pixelFormats444)
		}
		if offer.MaximumBitrate != 0 {
			t.Fatalf("MaximumBitrate = %d, want 0", offer.MaximumBitrate)
		}
		if !slices.Equal(offer.Codecs, []media.Codec{media.CodecHEVC}) {
			t.Fatalf("Codecs = %v, want [HEVC]", offer.Codecs)
		}
	})

	t.Run("proxy tunnel with auto single-band switches to 1 band SDR 4:2:0 cap and fallback codecs", func(t *testing.T) {
		pending, err := pendingHighPerformanceOptions(makeOptions(true))
		if err != nil {
			t.Fatalf("pendingHighPerformanceOptions: %v", err)
		}
		offer := resolveOfferForProxyTunnel(pending, true)
		if offer.TilesPerFrame != 1 {
			t.Fatalf("TilesPerFrame = %d, want 1", offer.TilesPerFrame)
		}
		wantFormats := media.PixelFormats(pixelFormats444) & media.PixelFormatsSDR420
		if offer.PixelFormats != wantFormats {
			t.Fatalf("PixelFormats = 0x%x, want 0x%x", offer.PixelFormats, wantFormats)
		}
		if offer.MaximumBitrate != 35_000_000 {
			t.Fatalf("MaximumBitrate = %d, want 35000000", offer.MaximumBitrate)
		}
		wantCodecs := []media.Codec{media.CodecHEVC, media.CodecH264}
		if !slices.Equal(offer.Codecs, wantCodecs) {
			t.Fatalf("Codecs = %v, want %v", offer.Codecs, wantCodecs)
		}
		if !offer.Audio || offer.VideoMode != media.VideoModeRemoteDesktop || !offer.ImmediatePlayout {
			t.Fatalf("unexpected non-overridden fields: %+v", offer)
		}
		// Ensure mutating the returned Codecs slice does not alias pending.singleBandCodecs.
		offer.Codecs[0] = media.CodecH264
		if pending.singleBandCodecs[0] != media.CodecHEVC {
			t.Fatal("resolveOfferForProxyTunnel aliased pending.singleBandCodecs")
		}
	})

	t.Run("proxy tunnel with auto single-band disabled preserves forced 4 bands and 4:4:4", func(t *testing.T) {
		pending, err := pendingHighPerformanceOptions(makeOptions(false))
		if err != nil {
			t.Fatalf("pendingHighPerformanceOptions: %v", err)
		}
		offer := resolveOfferForProxyTunnel(pending, true)
		if offer.TilesPerFrame != 4 {
			t.Fatalf("TilesPerFrame = %d, want 4", offer.TilesPerFrame)
		}
		if offer.PixelFormats != media.PixelFormats(pixelFormats444) {
			t.Fatalf("PixelFormats = 0x%x, want 0x%x", offer.PixelFormats, pixelFormats444)
		}
		if offer.MaximumBitrate != 0 {
			t.Fatalf("MaximumBitrate = %d, want 0", offer.MaximumBitrate)
		}
		if !slices.Equal(offer.Codecs, []media.Codec{media.CodecHEVC}) {
			t.Fatalf("Codecs = %v, want [HEVC]", offer.Codecs)
		}
	})

	t.Run("proxy tunnel with zero fallback bitrate and codecs preserves original bitrate and codecs", func(t *testing.T) {
		options := makeOptions(true)
		options.MaximumBitrate = 20_000_000
		options.SingleBandMaximumBitrate = 0
		options.SingleBandSupportedCodecs = 0
		pending, err := pendingHighPerformanceOptions(options)
		if err != nil {
			t.Fatalf("pendingHighPerformanceOptions: %v", err)
		}
		offer := resolveOfferForProxyTunnel(pending, true)
		if offer.TilesPerFrame != 1 {
			t.Fatalf("TilesPerFrame = %d, want 1", offer.TilesPerFrame)
		}
		if offer.PixelFormats != media.PixelFormatsSDR420 {
			t.Fatalf("PixelFormats = 0x%x, want 0x%x", offer.PixelFormats, media.PixelFormatsSDR420)
		}
		if offer.MaximumBitrate != 20_000_000 {
			t.Fatalf("MaximumBitrate = %d, want 20000000", offer.MaximumBitrate)
		}
		if !slices.Equal(offer.Codecs, []media.Codec{media.CodecHEVC}) {
			t.Fatalf("Codecs = %v, want [HEVC]", offer.Codecs)
		}
	})
}

func TestPendingHighPerformanceOptionsValidation(t *testing.T) {
	if _, err := pendingHighPerformanceOptions(nil); err == nil {
		t.Fatal("expected error for nil options")
	}
	options := NewHighPerformanceOptions()
	options.SingleBandSupportedCodecs = 1 << 4
	if _, err := pendingHighPerformanceOptions(options); err == nil {
		t.Fatal("expected error for invalid SingleBandSupportedCodecs bits")
	}

	options.SingleBandSupportedCodecs = DecoderCodecH264
	pending, err := pendingHighPerformanceOptions(options)
	if err != nil {
		t.Fatalf("unexpected error for valid SingleBandSupportedCodecs: %v", err)
	}
	if !slices.Equal(pending.singleBandCodecs, []media.Codec{media.CodecH264}) {
		t.Fatalf("singleBandCodecs = %v, want [H.264]", pending.singleBandCodecs)
	}
}

func TestRestartHighPerformanceSyncValidation(t *testing.T) {
	handler := &stubSessionHandler{}
	rdpOpts := NewSessionOptions()
	rdpOpts.Host = "127.0.0.1"
	rdpOpts.Protocol = ProtocolRDP
	rdpSession, err := NewSession(rdpOpts, handler)
	if err != nil {
		t.Fatal(err)
	}
	if err := rdpSession.RestartHighPerformance(NewHighPerformanceOptions()); err == nil {
		t.Fatal("expected error for RDP session")
	}

	rfbOpts := NewSessionOptions()
	rfbOpts.Host = "127.0.0.1"
	rfbSession, err := NewSession(rfbOpts, handler)
	if err != nil {
		t.Fatal(err)
	}
	invalid := NewHighPerformanceOptions()
	invalid.SingleBandSupportedCodecs = 1 << 3
	if err := rfbSession.RestartHighPerformance(invalid); err == nil {
		t.Fatal("expected error for invalid single-band codecs")
	}
	if err := rfbSession.RestartHighPerformance(NewHighPerformanceOptions()); err == nil {
		t.Fatal("expected error when session is not connected")
	}
}

func TestRunMediaRestartsCoalescesAndSerializes(t *testing.T) {
	newTestSession := func() (*Session, *stubSessionHandler) {
		handler := &stubSessionHandler{mediaStoppedCh: make(chan struct{}, 4)}
		opts := NewSessionOptions()
		opts.Host = "127.0.0.1"
		s, err := NewSession(opts, handler)
		if err != nil {
			t.Fatal(err)
		}
		return s, handler
	}

	mustPending := func(bands int32, autoSingleBand bool) pendingHighPerformance {
		opts := NewHighPerformanceOptions()
		opts.Bands = bands
		opts.AutoSingleBandOnProxyTunnel = autoSingleBand
		opts.PixelFormats = int32(media.PixelFormatsSDR420 | media.PixelFormat444FullRange)
		p, err := pendingHighPerformanceOptions(opts)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}

	t.Run("coalesces rapid toggle while StopMediaStream is in flight", func(t *testing.T) {
		s, _ := newTestSession()
		stopEntered := make(chan struct{})
		stopRelease := make(chan struct{})
		done := make(chan struct{})

		var stopCalls atomic.Int32
		var startedBands []int

		p1 := mustPending(1, false)
		p2 := mustPending(4, false)

		s.access.Lock()
		s.pendingMediaRestart = &p1
		s.restartingMedia = true
		s.access.Unlock()

		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error {
					stopCalls.Add(1)
					close(stopEntered)
					<-stopRelease
					return nil
				},
				func(offer media.OfferOptions, _ *media.OfferOptions) error {
					startedBands = append(startedBands, offer.TilesPerFrame)
					return nil
				},
				func() bool { return false },
			)
		}()

		<-stopEntered
		// Simulate rapid user toggle while StopMediaStream is still running.
		s.access.Lock()
		s.pendingMediaRestart = &p2
		s.access.Unlock()
		close(stopRelease)

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		if got := stopCalls.Load(); got != 1 {
			t.Fatalf("stopCalls = %d, want 1", got)
		}
		if !slices.Equal(startedBands, []int{4}) {
			t.Fatalf("startedBands = %v, want [4]", startedBands)
		}
	})

	t.Run("serializes second toggle arriving during StartMediaStream without overlap", func(t *testing.T) {
		s, _ := newTestSession()
		firstStartEntered := make(chan struct{})
		firstStartRelease := make(chan struct{})
		done := make(chan struct{})

		var active atomic.Int32
		var events []string
		var eventsMu sync.Mutex
		record := func(event string) {
			eventsMu.Lock()
			events = append(events, event)
			eventsMu.Unlock()
		}

		p1 := mustPending(1, false)
		p2 := mustPending(4, false)

		s.access.Lock()
		s.pendingMediaRestart = &p1
		s.restartingMedia = true
		s.access.Unlock()

		var startIndex atomic.Int32
		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error {
					if active.Add(1) != 1 {
						t.Error("overlapping media restart operation in stop")
					}
					record("stop")
					active.Add(-1)
					return nil
				},
				func(offer media.OfferOptions, _ *media.OfferOptions) error {
					if active.Add(1) != 1 {
						t.Error("overlapping media restart operation in start")
					}
					idx := startIndex.Add(1)
					if offer.TilesPerFrame == 1 {
						record("start:1")
					} else {
						record("start:4")
					}
					if idx == 1 {
						close(firstStartEntered)
						<-firstStartRelease
					}
					active.Add(-1)
					return nil
				},
				func() bool { return false },
			)
		}()

		<-firstStartEntered
		s.access.Lock()
		s.pendingMediaRestart = &p2
		s.access.Unlock()
		close(firstStartRelease)

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		want := []string{"stop", "start:1", "stop", "start:4"}
		if !slices.Equal(events, want) {
			t.Fatalf("events = %v, want %v", events, want)
		}
	})

	t.Run("exits cleanly if session disconnects during stop", func(t *testing.T) {
		s, handler := newTestSession()
		stopEntered := make(chan struct{})
		stopRelease := make(chan struct{})
		done := make(chan struct{})
		var startCalls atomic.Int32

		p1 := mustPending(4, true)
		s.access.Lock()
		s.pendingMediaRestart = &p1
		s.restartingMedia = true
		s.access.Unlock()

		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error {
					close(stopEntered)
					<-stopRelease
					return nil
				},
				func(media.OfferOptions, *media.OfferOptions) error {
					startCalls.Add(1)
					return nil
				},
				func() bool { return true },
			)
		}()

		<-stopEntered
		s.Disconnect()
		close(stopRelease)

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}
		if startCalls.Load() != 0 {
			t.Fatalf("startCalls = %d, want 0 after disconnect", startCalls.Load())
		}
		handler.mu.Lock()
		stoppedCount := len(handler.mediaStopped)
		handler.mu.Unlock()
		if stoppedCount != 0 {
			t.Fatalf("OnMediaStopped count = %d, want 0 after disconnect", stoppedCount)
		}
	})

	t.Run("reports error via OnMediaStopped when start fails without pending successor", func(t *testing.T) {
		s, handler := newTestSession()
		done := make(chan struct{})

		p1 := mustPending(4, true)
		s.access.Lock()
		s.pendingMediaRestart = &p1
		s.restartingMedia = true
		s.access.Unlock()

		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error { return nil },
				func(offer media.OfferOptions, _ *media.OfferOptions) error {
					// Verify proxy-tunnel resolution happened inside restart worker too.
					if offer.TilesPerFrame != 1 {
						t.Errorf("TilesPerFrame = %d, want 1 on proxy tunnel", offer.TilesPerFrame)
					}
					return errors.New("start failed")
				},
				func() bool { return true },
			)
		}()

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 2 ||
			handler.mediaStopped[0].code != MediaErrorRestarting ||
			handler.mediaStopped[1].code != MediaErrorNetwork {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting, MediaErrorNetwork]", handler.mediaStopped)
		}
	})

	t.Run("planned stop emits MediaErrorRestarting and clears plannedMediaStop after stop", func(t *testing.T) {
		s, handler := newTestSession()
		done := make(chan struct{})

		runningOffer := mustPending(1, false).offer
		ev := &mediaEvents{session: s, offer: runningOffer}
		ev.active.Store(true)
		s.access.Lock()
		s.highPerformance = ev
		s.access.Unlock()
		ev.VideoFormat(media.VideoFormat{Codec: media.CodecHEVC, Bands: 1, Height: 1080})

		pNext := mustPending(4, false)
		s.access.Lock()
		s.pendingMediaRestart = &pNext
		s.restartingMedia = true
		s.access.Unlock()

		var gotFallback *media.OfferOptions
		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error {
					// Simulate synchronous StreamStopped(nil) during planned StopMediaStream.
					ev.StreamStopped(nil)
					return nil
				},
				func(offer media.OfferOptions, fallback *media.OfferOptions) error {
					gotFallback = fallback
					return nil
				},
				func() bool { return false },
			)
		}()

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		s.access.Lock()
		plannedAfter := s.plannedMediaStop
		s.access.Unlock()
		if plannedAfter {
			t.Fatal("expected plannedMediaStop == false after runMediaRestarts")
		}
		if gotFallback == nil || gotFallback.TilesPerFrame != 1 {
			t.Fatalf("fallback = %+v, want 1-band lastRunningOffer", gotFallback)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting]", handler.mediaStopped)
		}
	})

	t.Run("rolls back to lastRunningOffer on synchronous start failure", func(t *testing.T) {
		s, handler := newTestSession()
		done := make(chan struct{})

		working := mustPending(1, false).offer
		pTarget := mustPending(4, false)
		s.access.Lock()
		s.lastRunningOffer = cloneOffer(&working)
		s.pendingMediaRestart = &pTarget
		s.restartingMedia = true
		s.access.Unlock()

		var attemptedBands []int
		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error { return nil },
				func(offer media.OfferOptions, fallback *media.OfferOptions) error {
					attemptedBands = append(attemptedBands, offer.TilesPerFrame)
					if offer.TilesPerFrame == 4 {
						if fallback == nil || fallback.TilesPerFrame != 1 {
							t.Errorf("expected 1-band fallback when starting 4-band, got %+v", fallback)
						}
						return errors.New("4-band start refused")
					}
					if fallback != nil {
						t.Errorf("rollback attempt must not chain another fallback, got %+v", fallback)
					}
					return nil
				},
				func() bool { return false },
			)
		}()

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		if !slices.Equal(attemptedBands, []int{4, 1}) {
			t.Fatalf("attemptedBands = %v, want [4 1]", attemptedBands)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("expected only MediaErrorRestarting (no fatal OnMediaStopped) after successful rollback, got %+v", handler.mediaStopped)
		}
	})

	t.Run("emits error when both restart and synchronous rollback fail", func(t *testing.T) {
		s, handler := newTestSession()
		done := make(chan struct{})

		working := mustPending(1, false).offer
		pTarget := mustPending(4, false)
		s.access.Lock()
		s.lastRunningOffer = cloneOffer(&working)
		s.pendingMediaRestart = &pTarget
		s.restartingMedia = true
		s.access.Unlock()

		var attemptedBands []int
		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error { return nil },
				func(offer media.OfferOptions, _ *media.OfferOptions) error {
					attemptedBands = append(attemptedBands, offer.TilesPerFrame)
					return errors.New("start failed")
				},
				func() bool { return false },
			)
		}()

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		if !slices.Equal(attemptedBands, []int{4, 1}) {
			t.Fatalf("attemptedBands = %v, want [4 1]", attemptedBands)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 2 ||
			handler.mediaStopped[0].code != MediaErrorRestarting ||
			handler.mediaStopped[1].code != MediaErrorNetwork {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting, MediaErrorNetwork]", handler.mediaStopped)
		}
	})

	t.Run("coalesced restart during stop emits MediaErrorRestarting for newer offer before start", func(t *testing.T) {
		s, handler := newTestSession()
		done := make(chan struct{})

		runningOffer := mustPending(1, false).offer
		ev := &mediaEvents{session: s, offer: runningOffer}
		ev.active.Store(true)
		s.access.Lock()
		s.highPerformance = ev
		s.access.Unlock()
		ev.VideoFormat(media.VideoFormat{Codec: media.CodecHEVC, Bands: 1, Height: 1080})

		p1 := mustPending(2, false)
		p2 := mustPending(4, false)
		s.access.Lock()
		s.pendingMediaRestart = &p1
		s.restartingMedia = true
		s.access.Unlock()

		var startedOffers []media.OfferOptions
		var restartingAtStart int
		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error {
					// Old stream stops and emits MediaErrorRestarting for p1.
					ev.StreamStopped(nil)
					// Newer restart p2 arrives before stop() finishes and coalesces.
					s.access.Lock()
					s.pendingMediaRestart = &p2
					s.access.Unlock()
					return nil
				},
				func(offer media.OfferOptions, _ *media.OfferOptions) error {
					handler.mu.Lock()
					restartingAtStart = len(handler.mediaStopped)
					handler.mu.Unlock()
					startedOffers = append(startedOffers, offer)
					return nil
				},
				func() bool { return false },
			)
		}()

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		if len(startedOffers) != 1 || startedOffers[0].TilesPerFrame != 4 {
			t.Fatalf("startedOffers = %+v, want single coalesced 4-band offer", startedOffers)
		}
		if restartingAtStart != 2 {
			t.Fatalf("expected 2 MediaErrorRestarting notifications before start(offer2), got %d", restartingAtStart)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 2 ||
			handler.mediaStopped[0].code != MediaErrorRestarting ||
			handler.mediaStopped[1].code != MediaErrorRestarting {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting, MediaErrorRestarting]", handler.mediaStopped)
		}
	})

	t.Run("empty stream restart emits MediaErrorRestarting before start", func(t *testing.T) {
		s, handler := newTestSession()
		done := make(chan struct{})

		p1 := mustPending(4, false)
		s.access.Lock()
		s.pendingMediaRestart = &p1
		s.restartingMedia = true
		s.access.Unlock()

		var restartingAtStart int
		go func() {
			defer close(done)
			s.runMediaRestarts(
				func() error { return nil }, // empty stream: no StreamStopped callback
				func(offer media.OfferOptions, _ *media.OfferOptions) error {
					handler.mu.Lock()
					restartingAtStart = len(handler.mediaStopped)
					handler.mu.Unlock()
					return nil
				},
				func() bool { return false },
			)
		}()

		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for runMediaRestarts")
		}

		if restartingAtStart != 1 {
			t.Fatalf("expected MediaErrorRestarting emitted before start on empty stream, got %d", restartingAtStart)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting]", handler.mediaStopped)
		}
	})
}

func TestMediaEventsAsyncRollbackAndStaleDrop(t *testing.T) {
	newTestSession := func() (*Session, *stubSessionHandler) {
		handler := &stubSessionHandler{mediaStoppedCh: make(chan struct{}, 8)}
		opts := NewSessionOptions()
		opts.Host = "127.0.0.1"
		s, err := NewSession(opts, handler)
		if err != nil {
			t.Fatal(err)
		}
		return s, handler
	}

	t.Run("async StreamStopped(refused) before VideoFormat emits MediaErrorRestarting and rolls back via restart queue", func(t *testing.T) {
		s, handler := newTestSession()
		fallbackOffer := media.OfferOptions{
			Codecs:        []media.Codec{media.CodecHEVC},
			PixelFormats:  media.PixelFormatsSDR420,
			TilesPerFrame: 1,
			Audio:         true,
		}
		targetOffer := media.OfferOptions{
			Codecs:        []media.Codec{media.CodecHEVC},
			PixelFormats:  media.PixelFormatsSDR420 | media.PixelFormat444FullRange,
			TilesPerFrame: 4,
			Audio:         true,
		}

		rolledBackCh := make(chan media.OfferOptions, 1)
		ev := &mediaEvents{
			session:       s,
			offer:         targetOffer,
			fallbackOffer: cloneOffer(&fallbackOffer),
			startFallback: func(offer media.OfferOptions) error {
				rolledBackCh <- offer
				return nil
			},
		}
		ev.active.Store(true)
		s.access.Lock()
		s.highPerformance = ev
		s.access.Unlock()

		ev.StreamStopped(&media.ServerError{Type: 1, SubCode: 2})

		select {
		case got := <-rolledBackCh:
			if got.TilesPerFrame != 1 || got.PixelFormats != media.PixelFormatsSDR420 {
				t.Fatalf("rolledBackOffer = %+v, want 1-band SDR 4:2:0 fallback", got)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for queued async rollback")
		}
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			s.access.Lock()
			done := !s.restartingMedia
			s.access.Unlock()
			if done {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting]", handler.mediaStopped)
		}
	})

	t.Run("async rollback failure emits rollback error after MediaErrorRestarting", func(t *testing.T) {
		s, handler := newTestSession()
		fallbackOffer := media.OfferOptions{
			Codecs:        []media.Codec{media.CodecHEVC},
			PixelFormats:  media.PixelFormatsSDR420,
			TilesPerFrame: 1,
		}
		ev := &mediaEvents{
			session:       s,
			offer:         media.OfferOptions{TilesPerFrame: 4},
			fallbackOffer: cloneOffer(&fallbackOffer),
			startFallback: func(media.OfferOptions) error {
				return errors.New("rollback failed")
			},
		}
		ev.active.Store(true)
		s.access.Lock()
		s.highPerformance = ev
		s.access.Unlock()

		ev.StreamStopped(&media.ServerError{Type: 1, SubCode: 2})

		for range 2 {
			select {
			case <-handler.mediaStoppedCh:
			case <-time.After(2 * time.Second):
				t.Fatal("timed out waiting for rollback failure notification")
			}
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 2 ||
			handler.mediaStopped[0].code != MediaErrorRestarting ||
			handler.mediaStopped[1].code != MediaErrorNetwork {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting, MediaErrorNetwork]", handler.mediaStopped)
		}
	})

	t.Run("async StreamStopped(refused) skips rollback when newer restart is already queued", func(t *testing.T) {
		s, handler := newTestSession()
		fallbackOffer := media.OfferOptions{TilesPerFrame: 1}
		rollbackCalled := false
		ev := &mediaEvents{
			session:       s,
			offer:         media.OfferOptions{TilesPerFrame: 4},
			fallbackOffer: cloneOffer(&fallbackOffer),
			startFallback: func(media.OfferOptions) error {
				rollbackCalled = true
				return nil
			},
		}
		ev.active.Store(true)
		s.access.Lock()
		s.highPerformance = ev
		s.restartingMedia = true
		s.pendingMediaRestart = &pendingHighPerformance{offer: media.OfferOptions{TilesPerFrame: 1}}
		s.access.Unlock()

		ev.StreamStopped(&media.ServerError{Type: 1, SubCode: 2})

		if rollbackCalled {
			t.Fatal("expected rollback to be skipped while a newer restart is already queued")
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting]", handler.mediaStopped)
		}
	})

	t.Run("fast async refusal while restart worker is still in start() queues rollback on active worker", func(t *testing.T) {
		s, handler := newTestSession()
		fallbackOffer := media.OfferOptions{
			Codecs:        []media.Codec{media.CodecHEVC},
			PixelFormats:  media.PixelFormatsSDR420,
			TilesPerFrame: 1,
			Audio:         true,
		}
		targetOffer := media.OfferOptions{
			Codecs:        []media.Codec{media.CodecHEVC},
			PixelFormats:  media.PixelFormatsSDR420 | media.PixelFormat444FullRange,
			TilesPerFrame: 4,
			Audio:         true,
		}

		s.access.Lock()
		s.lastRunningOffer = cloneOffer(&fallbackOffer)
		s.pendingMediaRestart = &pendingHighPerformance{offer: targetOffer}
		s.restartingMedia = true
		s.access.Unlock()

		var starts []media.OfferOptions
		rollbackStarted := make(chan struct{}, 1)
		workerDone := make(chan struct{})
		go func() {
			defer close(workerDone)
			s.runMediaRestarts(
				func() error { return nil },
				func(offer media.OfferOptions, fb *media.OfferOptions) error {
					starts = append(starts, offer)
					if len(starts) == 1 {
						ev := &mediaEvents{
							session:       s,
							offer:         offer,
							fallbackOffer: cloneOffer(fb),
						}
						ev.active.Store(true)
						s.access.Lock()
						s.highPerformance = ev
						s.access.Unlock()
						// Simulate fast async server refusal arriving before start() returns.
						ev.StreamStopped(&media.ServerError{Type: 1, SubCode: 2})
						return nil
					}
					rollbackStarted <- struct{}{}
					return nil
				},
				func() bool { return false },
			)
		}()

		select {
		case <-rollbackStarted:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for rollback after fast refusal during active restart worker")
		}
		select {
		case <-workerDone:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for restart worker to exit")
		}
		if len(starts) != 2 || starts[0].TilesPerFrame != 4 || starts[1].TilesPerFrame != 1 {
			t.Fatalf("starts = %+v, want [4-band target, 1-band rollback]", starts)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 2 ||
			handler.mediaStopped[0].code != MediaErrorRestarting ||
			handler.mediaStopped[1].code != MediaErrorRestarting {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRestarting, MediaErrorRestarting]", handler.mediaStopped)
		}
	})

	t.Run("StreamStopped(refused) after VideoFormat does not roll back", func(t *testing.T) {
		s, handler := newTestSession()
		fallbackOffer := media.OfferOptions{TilesPerFrame: 1}
		rollbackCalled := false
		ev := &mediaEvents{
			session:       s,
			offer:         media.OfferOptions{TilesPerFrame: 4},
			fallbackOffer: cloneOffer(&fallbackOffer),
			startFallback: func(media.OfferOptions) error {
				rollbackCalled = true
				return nil
			},
		}
		ev.active.Store(true)
		s.access.Lock()
		s.highPerformance = ev
		s.access.Unlock()

		ev.VideoFormat(media.VideoFormat{Codec: media.CodecHEVC, Bands: 4, Height: 1080})
		ev.StreamStopped(&media.ServerError{Type: 1, SubCode: 2})

		if rollbackCalled {
			t.Fatal("expected no rollback once VideoFormat has already arrived")
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRefused {
			t.Fatalf("mediaStopped = %+v, want [MediaErrorRefused]", handler.mediaStopped)
		}
	})

	t.Run("stale mediaEvents callbacks are dropped after superseding", func(t *testing.T) {
		s, handler := newTestSession()
		oldEv := &mediaEvents{session: s, offer: media.OfferOptions{TilesPerFrame: 1}}
		oldEv.active.Store(true)
		newEv := &mediaEvents{session: s, offer: media.OfferOptions{TilesPerFrame: 4}}
		newEv.active.Store(true)

		s.access.Lock()
		s.highPerformance = oldEv
		oldEv.active.Store(false)
		s.highPerformance = newEv
		s.access.Unlock()

		oldEv.VideoFormat(media.VideoFormat{Codec: media.CodecHEVC, Bands: 1, Height: 1080})
		oldEv.VideoAccessUnit(media.VideoAccessUnit{Data: []byte{1, 2, 3}})
		oldEv.AudioFormat(media.AudioFormat{SampleRate: 48000, Channels: 2})
		oldEv.AudioPacket(media.AudioPacket{Data: []byte{4, 5, 6}})
		oldEv.StreamStopped(errors.New("stale stop"))

		handler.mu.Lock()
		defer handler.mu.Unlock()
		if handler.videoFormats != 0 || handler.videoUnits != 0 || handler.audioFormats != 0 || handler.audioUnits != 0 || len(handler.mediaStopped) != 0 {
			t.Fatalf("stale callbacks leaked: vf=%d vu=%d af=%d au=%d stopped=%+v",
				handler.videoFormats, handler.videoUnits, handler.audioFormats, handler.audioUnits, handler.mediaStopped)
		}
	})
}

func TestShouldApplySetupHDR(t *testing.T) {
	sdr420 := &media.OfferOptions{PixelFormats: media.PixelFormatsSDR420}
	hdr444 := &media.OfferOptions{PixelFormats: media.PixelFormatsSDR420 | media.PixelFormat444TenBitFullRange}

	if shouldApplySetupHDR(true, sdr420) {
		t.Fatal("expected HDR=true to be skipped when resolvedOffer stepped down to SDR 4:2:0")
	}
	if !shouldApplySetupHDR(true, hdr444) {
		t.Fatal("expected HDR=true to apply when resolvedOffer includes 4:4:4 10-bit")
	}
	if !shouldApplySetupHDR(true, nil) {
		t.Fatal("expected HDR=true to apply when resolvedOffer is nil")
	}
	if !shouldApplySetupHDR(false, sdr420) {
		t.Fatal("expected HDR=false to always apply")
	}
}

func TestStopHighPerformanceInvalidatesInFlightRestartWorker(t *testing.T) {
	t.Run("cancels queued restart before start runs", func(t *testing.T) {
		handler := &stubSessionHandler{}
		s := &Session{
			options:         SessionOptions{Protocol: ProtocolRFB},
			handler:         handler,
			done:            make(chan struct{}),
			restartingMedia: true,
			pendingMediaRestart: &pendingHighPerformance{
				offer: media.OfferOptions{Codecs: []media.Codec{media.CodecHEVC}, TilesPerFrame: 1},
			},
		}

		stopEntered := make(chan struct{})
		releaseStop := make(chan struct{})
		var startCalls atomic.Int32
		workerDone := make(chan struct{})
		go func() {
			defer close(workerDone)
			s.runMediaRestarts(
				func() error {
					close(stopEntered)
					<-releaseStop
					return nil
				},
				func(media.OfferOptions, *media.OfferOptions) error {
					startCalls.Add(1)
					return errors.New("should not run")
				},
				func() bool { return false },
			)
		}()

		<-stopEntered
		s.StopHighPerformance()
		close(releaseStop)
		<-workerDone

		if got := startCalls.Load(); got != 0 {
			t.Fatalf("start called %d times after StopHighPerformance, want 0", got)
		}
		s.access.Lock()
		gen := s.mediaGeneration
		restarting := s.restartingMedia
		pending := s.pendingMediaRestart
		s.access.Unlock()
		if gen != 1 {
			t.Fatalf("mediaGeneration = %d, want 1", gen)
		}
		if restarting || pending != nil {
			t.Fatalf("expected worker state cleared: restarting=%v pending=%v", restarting, pending)
		}
		handler.mu.Lock()
		stoppedLen := len(handler.mediaStopped)
		handler.mu.Unlock()
		if stoppedLen != 0 {
			t.Fatalf("unexpected OnMediaStopped calls: %+v", handler.mediaStopped)
		}
	})

	t.Run("stops newly started stream and skips rollback/OnMediaStopped when invalidated mid-start", func(t *testing.T) {
		handler := &stubSessionHandler{}
		prevOffer := media.OfferOptions{Codecs: []media.Codec{media.CodecH264}, TilesPerFrame: 1}
		s := &Session{
			options:          SessionOptions{Protocol: ProtocolRFB},
			handler:          handler,
			done:             make(chan struct{}),
			lastRunningOffer: &prevOffer,
			restartingMedia:  true,
			pendingMediaRestart: &pendingHighPerformance{
				offer: media.OfferOptions{Codecs: []media.Codec{media.CodecHEVC}, TilesPerFrame: 4},
			},
		}

		var stopCalls atomic.Int32
		var startCalls atomic.Int32
		workerDone := make(chan struct{})
		go func() {
			defer close(workerDone)
			s.runMediaRestarts(
				func() error {
					stopCalls.Add(1)
					return nil
				},
				func(media.OfferOptions, *media.OfferOptions) error {
					startCalls.Add(1)
					s.StopHighPerformance()
					return nil
				},
				func() bool { return false },
			)
		}()
		<-workerDone

		if got := startCalls.Load(); got != 1 {
			t.Fatalf("startCalls = %d, want 1", got)
		}
		if got := stopCalls.Load(); got != 2 {
			t.Fatalf("stopCalls = %d, want 2 (pre-start stop + post-invalidation stop)", got)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("unexpected OnMediaStopped calls (want only pre-start MediaErrorRestarting): %+v", handler.mediaStopped)
		}
	})

	t.Run("skips rollback and OnMediaStopped when start fails after StopHighPerformance", func(t *testing.T) {
		handler := &stubSessionHandler{}
		prevOffer := media.OfferOptions{Codecs: []media.Codec{media.CodecH264}, TilesPerFrame: 1}
		s := &Session{
			options:          SessionOptions{Protocol: ProtocolRFB},
			handler:          handler,
			done:             make(chan struct{}),
			lastRunningOffer: &prevOffer,
			restartingMedia:  true,
			pendingMediaRestart: &pendingHighPerformance{
				offer: media.OfferOptions{Codecs: []media.Codec{media.CodecHEVC}, TilesPerFrame: 4},
			},
		}

		var startCalls atomic.Int32
		workerDone := make(chan struct{})
		go func() {
			defer close(workerDone)
			s.runMediaRestarts(
				func() error { return nil },
				func(media.OfferOptions, *media.OfferOptions) error {
					startCalls.Add(1)
					s.StopHighPerformance()
					return errors.New("start failed")
				},
				func() bool { return false },
			)
		}()
		<-workerDone

		if got := startCalls.Load(); got != 1 {
			t.Fatalf("startCalls = %d, want 1 (must not attempt rollback)", got)
		}
		handler.mu.Lock()
		defer handler.mu.Unlock()
		if len(handler.mediaStopped) != 1 || handler.mediaStopped[0].code != MediaErrorRestarting {
			t.Fatalf("unexpected OnMediaStopped calls (want only pre-start MediaErrorRestarting): %+v", handler.mediaStopped)
		}
	})
}

type mockRFBHandler struct {
	*sessionEvents
}

func (mockRFBHandler) ResizeFramebuffer(width, height int) (*bgra.Image, error) {
	return bgra.New(width, height), nil
}

func dialMockRFBClient(t *testing.T) *rfb.Client {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = conn.Write([]byte("RFB 003.008\n"))
		var clientVer [12]byte
		if _, err := io.ReadFull(conn, clientVer[:]); err != nil {
			return
		}
		// Offer SecurityNone (1)
		_, _ = conn.Write([]byte{1, 1})
		var secChoice [1]byte
		if _, err := io.ReadFull(conn, secChoice[:]); err != nil {
			return
		}
		// SecurityResult OK (0)
		_, _ = conn.Write([]byte{0, 0, 0, 0})
		var clientInit [1]byte
		if _, err := io.ReadFull(conn, clientInit[:]); err != nil {
			return
		}
		// ServerInit: 64x64 + 16-byte pixel format + 4-byte name len (0)
		var serverInit [24]byte
		binary.BigEndian.PutUint16(serverInit[0:], 64)
		binary.BigEndian.PutUint16(serverInit[2:], 64)
		serverInit[4] = 32
		serverInit[5] = 24
		serverInit[7] = 1
		binary.BigEndian.PutUint16(serverInit[8:], 255)
		binary.BigEndian.PutUint16(serverInit[10:], 255)
		binary.BigEndian.PutUint16(serverInit[12:], 255)
		_, _ = conn.Write(serverInit[:])
		_, _ = io.Copy(io.Discard, conn)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	client, err := rfb.Dial(ctx, rfb.Options{
		Address: ln.Addr().String(),
		Methods: []rfb.Method{{Type: rfb.SecurityNone}},
		Logger:  slog.New(slog.DiscardHandler),
	}, mockRFBHandler{sessionEvents: &sessionEvents{session: &Session{handler: &stubSessionHandler{}, done: make(chan struct{})}}})
	if err != nil {
		t.Fatalf("rfb.Dial: %v", err)
	}
	t.Cleanup(func() { _ = client.Close() })
	return client
}

func TestStartHighPerformanceHandsOffToInFlightRestartWorker(t *testing.T) {
	client := dialMockRFBClient(t)
	handler := &stubSessionHandler{}
	s := &Session{
		options:         SessionOptions{Protocol: ProtocolRFB},
		handler:         handler,
		done:            make(chan struct{}),
		remote:          rfbRemote{Client: client},
		restartingMedia: true,
		pendingMediaRestart: &pendingHighPerformance{
			offer: media.OfferOptions{Codecs: []media.Codec{media.CodecHEVC}, TilesPerFrame: 1},
		},
	}

	stopEntered := make(chan struct{})
	releaseStop := make(chan struct{})
	var startOffers []media.OfferOptions
	var startMu sync.Mutex
	workerDone := make(chan struct{})
	go func() {
		defer close(workerDone)
		s.runMediaRestartsWithStart(
			func() error {
				close(stopEntered)
				<-releaseStop
				return nil
			},
			func(offer media.OfferOptions, _ *media.OfferOptions, _ uint64) error {
				startMu.Lock()
				startOffers = append(startOffers, offer)
				startMu.Unlock()
				return nil
			},
			func() bool { return false },
		)
	}()

	<-stopEntered
	opts := NewHighPerformanceOptions()
	opts.MaximumBitrate = 12_000_000
	if err := s.StartHighPerformance(opts); err != nil {
		t.Fatalf("StartHighPerformance during in-flight restart: %v", err)
	}
	close(releaseStop)
	<-workerDone

	startMu.Lock()
	defer startMu.Unlock()
	if len(startOffers) != 1 {
		t.Fatalf("restart worker start called %d times, want 1", len(startOffers))
	}
	if startOffers[0].MaximumBitrate != 12_000_000 {
		t.Fatalf("started MaximumBitrate = %d, want 12000000", startOffers[0].MaximumBitrate)
	}
	s.access.Lock()
	restarting := s.restartingMedia
	pending := s.pendingMediaRestart
	s.access.Unlock()
	if restarting || pending != nil {
		t.Fatalf("expected restart worker state cleared: restarting=%v pending=%v", restarting, pending)
	}
}
