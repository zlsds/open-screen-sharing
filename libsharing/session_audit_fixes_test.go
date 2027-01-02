package libsharing

import (
	"context"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

func TestRFBOptionsDefaultDialTimeout(t *testing.T) {
	opts := NewSessionOptions()
	opts.Host = "192.168.173.208"
	opts.Port = 5900
	opts.LoginType = LoginNone

	rfbOpts, err := rfbOptions(opts, func(string) {})
	if err != nil {
		t.Fatalf("rfbOptions: %v", err)
	}
	if rfbOpts.DialTimeout != 8*time.Second {
		t.Fatalf("rfbOptions.DialTimeout = %v, want 8s", rfbOpts.DialTimeout)
	}
}

func TestSessionConnectNoRelayFallbackAfterPrepare(t *testing.T) {
	origDial := rfbDial
	t.Cleanup(func() { rfbDial = origDial })

	t.Run("does not fall back to direct RFB after relay Prepare consumed setup", func(t *testing.T) {
		mockClient := dialMockRFBClient(t)

		disconnected := make(chan int32, 1)
		handler := &stateCaptureHandler{disconnected: disconnected}
		opts := NewSessionOptions()
		opts.Host = "127.0.0.1"
		opts.Port = 5900
		opts.LoginType = LoginNone
		opts.RelayEnabled = true
		opts.RelayRFBPort = 5901

		s, err := NewSession(opts, handler)
		if err != nil {
			t.Fatalf("NewSession: %v", err)
		}
		if err := s.SetQuality(QualityHigh); err != nil {
			t.Fatalf("SetQuality: %v", err)
		}

		// Plant a residual highPerformance entry to verify cleanup when relay fails post-Prepare.
		staleEv := &mediaEvents{session: s, offer: media.OfferOptions{TilesPerFrame: 1}}
		staleEv.active.Store(true)

		var dialAddrs []string
		var mu sync.Mutex
		rfbDial = func(ctx context.Context, dialOpts rfb.Options, events rfb.Handler) (*rfb.Client, error) {
			mu.Lock()
			dialAddrs = append(dialAddrs, dialOpts.Address)
			mu.Unlock()
			if dialOpts.Prepare != nil {
				if err := dialOpts.Prepare(mockClient); err != nil {
					return nil, err
				}
			}
			// Simulate media stream started during Prepare before the relay connection drops.
			s.access.Lock()
			s.highPerformance = staleEv
			s.access.Unlock()
			return nil, io.EOF
		}

		if err := s.Connect(); err != nil {
			t.Fatalf("Connect: %v", err)
		}
		select {
		case code := <-disconnected:
			if code != ErrorNetwork {
				t.Fatalf("disconnect error code = %d, want ErrorNetwork (%d)", code, ErrorNetwork)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for disconnect after post-Prepare relay failure")
		}

		mu.Lock()
		addrs := append([]string(nil), dialAddrs...)
		mu.Unlock()
		if len(addrs) != 1 || addrs[0] != "127.0.0.1:5901" {
			t.Fatalf("dialAddrs = %v, want single relay dial [127.0.0.1:5901] without direct fallback", addrs)
		}
		if s.relayDisabledForSession.Load() {
			t.Fatal("relayDisabledForSession must stay false when failing post-Prepare")
		}
		s.access.Lock()
		hp := s.highPerformance
		s.access.Unlock()
		if hp != nil {
			t.Fatalf("expected residual s.highPerformance to be cleared, got %+v", hp)
		}
		if staleEv.active.Load() {
			t.Fatal("expected residual highPerformance.active to be false")
		}
	})

	t.Run("falls back to direct RFB when relay fails before Prepare", func(t *testing.T) {
		disconnected := make(chan int32, 1)
		handler := &stateCaptureHandler{disconnected: disconnected}
		opts := NewSessionOptions()
		opts.Host = "127.0.0.1"
		opts.Port = 5900
		opts.LoginType = LoginNone
		opts.RelayEnabled = true
		opts.RelayRFBPort = 5901

		s, err := NewSession(opts, handler)
		if err != nil {
			t.Fatalf("NewSession: %v", err)
		}

		var dialAddrs []string
		var mu sync.Mutex
		rfbDial = func(ctx context.Context, dialOpts rfb.Options, events rfb.Handler) (*rfb.Client, error) {
			mu.Lock()
			dialAddrs = append(dialAddrs, dialOpts.Address)
			mu.Unlock()
			if dialOpts.Address == "127.0.0.1:5901" {
				return nil, &net.OpError{Op: "dial", Net: "tcp", Err: context.DeadlineExceeded}
			}
			return nil, rfb.ErrAuthenticationFailed
		}

		if err := s.Connect(); err != nil {
			t.Fatalf("Connect: %v", err)
		}
		select {
		case code := <-disconnected:
			if code != ErrorAuthentication {
				t.Fatalf("disconnect error code = %d, want ErrorAuthentication (%d)", code, ErrorAuthentication)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for disconnect")
		}

		mu.Lock()
		addrs := append([]string(nil), dialAddrs...)
		mu.Unlock()
		if len(addrs) != 2 || addrs[0] != "127.0.0.1:5901" || addrs[1] != "127.0.0.1:5900" {
			t.Fatalf("dialAddrs = %v, want [127.0.0.1:5901 127.0.0.1:5900]", addrs)
		}
		if !s.relayDisabledForSession.Load() {
			t.Fatal("expected relayDisabledForSession == true after pre-Prepare fallback")
		}
	})

	t.Run("staggered Happy Eyeballs connects direct after 150ms when relay blackholes", func(t *testing.T) {
		origStagger := relayRFBStaggerDelay
		relayRFBStaggerDelay = 60 * time.Millisecond
		t.Cleanup(func() { relayRFBStaggerDelay = origStagger })

		mockClient := dialMockRFBClient(t)
		connectedCh := make(chan struct{}, 1)
		handler := &stateCaptureHandler{
			disconnected: make(chan int32, 1),
			connected:    connectedCh,
		}
		opts := NewSessionOptions()
		opts.Host = "127.0.0.1"
		opts.Port = 5900
		opts.LoginType = LoginNone
		opts.RelayEnabled = true
		opts.RelayRFBPort = 5901

		s, err := NewSession(opts, handler)
		if err != nil {
			t.Fatalf("NewSession: %v", err)
		}

		relayCanceled := make(chan struct{}, 1)
		var directPrepareSawRelayDisabled atomic.Bool
		rfbDial = func(ctx context.Context, dialOpts rfb.Options, events rfb.Handler) (*rfb.Client, error) {
			if dialOpts.Address == "127.0.0.1:5901" {
				// Simulate blackholed :5901 that would hang for 600ms unless canceled.
				select {
				case <-ctx.Done():
					select {
					case relayCanceled <- struct{}{}:
					default:
					}
					return nil, ctx.Err()
				case <-time.After(600 * time.Millisecond):
					return nil, context.DeadlineExceeded
				}
			}
			if dialOpts.Prepare != nil {
				if err := dialOpts.Prepare(mockClient); err != nil {
					return nil, err
				}
				directPrepareSawRelayDisabled.Store(s.relayDisabledForSession.Load())
			}
			return mockClient, nil
		}

		start := time.Now()
		if err := s.Connect(); err != nil {
			t.Fatalf("Connect: %v", err)
		}
		select {
		case <-connectedCh:
		case <-time.After(1 * time.Second):
			t.Fatal("timed out waiting for staggered direct RFB connect")
		}
		elapsed := time.Since(start)
		if elapsed >= 350*time.Millisecond {
			t.Fatalf("Happy Eyeballs took %v, want well under 600ms relay timeout", elapsed)
		}
		if !directPrepareSawRelayDisabled.Load() {
			t.Fatal("expected relayDisabledForSession == true before direct Prepare applied setup")
		}
		select {
		case <-relayCanceled:
		case <-time.After(500 * time.Millisecond):
			t.Fatal("expected losing relay dial context to be canceled when direct won")
		}
		s.Abort()
	})

	t.Run("staggered Happy Eyeballs lets relay win and cancels direct when relay enters Prepare first", func(t *testing.T) {
		origStagger := relayRFBStaggerDelay
		relayRFBStaggerDelay = 30 * time.Millisecond
		t.Cleanup(func() { relayRFBStaggerDelay = origStagger })

		mockClient := dialMockRFBClient(t)
		connectedCh := make(chan struct{}, 1)
		handler := &stateCaptureHandler{
			disconnected: make(chan int32, 1),
			connected:    connectedCh,
		}
		opts := NewSessionOptions()
		opts.Host = "127.0.0.1"
		opts.Port = 5900
		opts.LoginType = LoginNone
		opts.RelayEnabled = true
		opts.RelayRFBPort = 5901

		s, err := NewSession(opts, handler)
		if err != nil {
			t.Fatalf("NewSession: %v", err)
		}

		directStarted := make(chan struct{}, 1)
		directCanceled := make(chan struct{}, 1)
		rfbDial = func(ctx context.Context, dialOpts rfb.Options, events rfb.Handler) (*rfb.Client, error) {
			if dialOpts.Address == "127.0.0.1:5901" {
				// Wait until direct has started after stagger, then relay wins Prepare first.
				select {
				case <-directStarted:
				case <-ctx.Done():
					return nil, ctx.Err()
				}
				if dialOpts.Prepare != nil {
					if err := dialOpts.Prepare(mockClient); err != nil {
						return nil, err
					}
				}
				return mockClient, nil
			}
			select {
			case directStarted <- struct{}{}:
			default:
			}
			select {
			case <-ctx.Done():
				select {
				case directCanceled <- struct{}{}:
				default:
				}
				return nil, ctx.Err()
			case <-time.After(500 * time.Millisecond):
				return nil, context.DeadlineExceeded
			}
		}

		if err := s.Connect(); err != nil {
			t.Fatalf("Connect: %v", err)
		}
		select {
		case <-connectedCh:
		case <-time.After(1 * time.Second):
			t.Fatal("timed out waiting for relay win")
		}
		if s.relayDisabledForSession.Load() {
			t.Fatal("expected relayDisabledForSession == false when relay won")
		}
		select {
		case <-directCanceled:
		case <-time.After(500 * time.Millisecond):
			t.Fatal("expected direct dial context to be canceled when relay won")
		}
		s.Abort()
	})
}

type stateCaptureHandler struct {
	stubSessionHandler
	disconnected chan int32
	connected    chan struct{}
}

func (h *stateCaptureHandler) OnStateChanged(state int32, errorCode int32, message string) {
	if state == StateConnected && h.connected != nil {
		select {
		case h.connected <- struct{}{}:
		default:
		}
	}
	if state == StateDisconnected {
		select {
		case h.disconnected <- errorCode:
		default:
		}
	}
}

type hangingCloseRemote struct {
	closeEntered chan struct{}
	abortCalled  chan struct{}
	abortOnce    sync.Once
	aborted      atomic.Bool
}

func newHangingCloseRemote() *hangingCloseRemote {
	return &hangingCloseRemote{
		closeEntered: make(chan struct{}),
		abortCalled:  make(chan struct{}),
	}
}

func (r *hangingCloseRemote) Run() error               { return nil }
func (r *hangingCloseRemote) serverInfo() ServerInfo   { return ServerInfo{} }
func (r *hangingCloseRemote) statistics(*Statistics)   {}
func (r *hangingCloseRemote) apply(sessionSetup)       {}
func (r *hangingCloseRemote) setVisible(bool) error   { return nil }
func (r *hangingCloseRemote) setKeepsAwake(bool) error { return nil }
func (r *hangingCloseRemote) Close() error {
	close(r.closeEntered)
	<-r.abortCalled
	return nil
}
func (r *hangingCloseRemote) Abort() error {
	r.aborted.Store(true)
	r.abortOnce.Do(func() { close(r.abortCalled) })
	return nil
}
func (r *hangingCloseRemote) SetFramebuffer(*bgra.Image) error                       { return nil }
func (r *hangingCloseRemote) SetVirtualDisplay(int, int, float64, int, int) error    { return nil }
func (r *hangingCloseRemote) RequestRefresh() error                                  { return nil }
func (r *hangingCloseRemote) SendPointer(int, int, uint8, int) error                 { return nil }
func (r *hangingCloseRemote) SendScroll(int, int, float64, float64) error            { return nil }
func (r *hangingCloseRemote) SendKey(uint32, bool) error                             { return nil }
func (r *hangingCloseRemote) SendKeyCode(uint16, int32, uint32, bool) error          { return nil }
func (r *hangingCloseRemote) SendText(string) error                                  { return nil }
func (r *hangingCloseRemote) SendTouches([]Touch) error                              { return nil }
func (r *hangingCloseRemote) SetClipboard(Clipboard) error                           { return nil }
func (r *hangingCloseRemote) SetClipboardSync(Clipboard) error                       { return nil }
func (r *hangingCloseRemote) PasteClipboard(Clipboard) error                         { return nil }
func (r *hangingCloseRemote) SetSharedClipboard(bool) error                          { return nil }
func (r *hangingCloseRemote) RequestClipboard() error                                { return nil }

func TestSessionDisconnectAndAbortCloseTimeouts(t *testing.T) {
	if disconnectCloseTimeout != 2500*time.Millisecond {
		t.Fatalf("default disconnectCloseTimeout = %v, want 2.5s", disconnectCloseTimeout)
	}
	if abortCloseTimeout != 200*time.Millisecond {
		t.Fatalf("default abortCloseTimeout = %v, want 200ms", abortCloseTimeout)
	}

	t.Run("Disconnect escalates to Abort after disconnectCloseTimeout", func(t *testing.T) {
		orig := disconnectCloseTimeout
		disconnectCloseTimeout = 40 * time.Millisecond
		t.Cleanup(func() { disconnectCloseTimeout = orig })

		r := newHangingCloseRemote()
		s := &Session{
			handler: &stubSessionHandler{},
			done:    make(chan struct{}),
			remote:  r,
		}
		start := time.Now()
		s.Disconnect()

		select {
		case <-r.abortCalled:
		case <-time.After(500 * time.Millisecond):
			t.Fatal("Disconnect did not escalate to Abort after timeout")
		}
		if elapsed := time.Since(start); elapsed < 30*time.Millisecond {
			t.Fatalf("Disconnect aborted too early: %v", elapsed)
		}
	})

	t.Run("Abort escalates quickly within 200ms budget", func(t *testing.T) {
		r := newHangingCloseRemote()
		s := &Session{
			handler: &stubSessionHandler{},
			done:    make(chan struct{}),
			remote:  r,
		}
		start := time.Now()
		s.Abort()

		select {
		case <-r.abortCalled:
		case <-time.After(600 * time.Millisecond):
			t.Fatal("Abort did not escalate within 200ms budget")
		}
		if elapsed := time.Since(start); elapsed < 150*time.Millisecond || elapsed > 500*time.Millisecond {
			t.Fatalf("unexpected Abort escalation timing: %v (want ~200ms)", elapsed)
		}
	})
}
