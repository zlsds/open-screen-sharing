package libsharing

import (
	"context"
	"errors"
	"io"
	"math"
	"net"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/rdp"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

type SessionHandler interface {
	OnStateChanged(state int32, errorCode int32, message string)
	OnServerInfo(info ServerInfo)
	OnServerCertificate(fingerprint string)

	OnFramebufferResize(width int32, height int32)

	OnFramebufferUpdate(update FramebufferUpdate)
	OnCursorImage(cursor *CursorImage)
	OnCursorPosition(x int32, y int32)
	OnDisplays(displays DisplayList)
	OnClipboard(clipboard Clipboard)
	OnClipboardProblem(kind int32, message string)
	OnBell()
	OnKeyboardSource(sourceID string, flags int64, secureInput bool)

	OnStatus(status int32)
	OnAppleStatus(code int32, name string)

	OnPrompt(prompt Prompt)

	OnVideoFormat(format VideoFormat)
	OnVideoAccessUnit(unit VideoAccessUnit)
	OnAudioFormat(format AudioFormat)
	OnAudioPacket(packet AudioPacket)
	OnMicrophoneOpened(format AudioFormat)
	OnMicrophoneClosed()

	OnMediaStopped(errorCode int32, message string)

	OnFileTransferProgress(transferID int64, transferred int64, total int64)

	OnFileTransferFinished(transferID int64, name string, errorCode int32, message string)

	OnDropDestination(dragID int64, path string)
	OnRemoteDrag(drag *RemoteDrag)

	OnDeviceInfo(model string, deviceColor string, enclosureColor string)
}

type remoteHolder struct {
	remote remote
}

type Session struct {
	options SessionOptions
	handler SessionHandler

	access              sync.Mutex
	remote              remote
	activeRemote        atomic.Pointer[remoteHolder]
	cancel              context.CancelFunc
	resizing            bool
	attached            *bgra.Image
	prompts             map[int64]chan int32
	nextPrompt          int64
	ending              atomic.Bool
	disconnecting       bool
	finished            bool
	takenOver           bool
	highPerformance        *mediaEvents
	lastRunningOffer       *media.OfferOptions
	plannedMediaStop       bool
	plannedRestartNotified bool
	pendingMediaRestart    *pendingHighPerformance
	restartingMedia     bool
	mediaGeneration     uint64
	peerMessages        []uint32
	setup               sessionSetup

	done             chan struct{}
	doneOnce         sync.Once
	displayRequested chan struct{}

	resizeWidth  int
	resizeHeight int

	pictureEncoding         atomic.Int64
	supportsTouch           atomic.Bool
	relayDisabledForSession atomic.Bool
}

func NewSession(options *SessionOptions, handler SessionHandler) (*Session, error) {
	if options.Host == "" {
		return nil, E.New("host is required")
	}
	if options.Port <= 0 || options.Port > 65535 {
		return nil, E.New("invalid port ", options.Port, "; it must be 1 to 65535")
	}
	if options.Protocol != ProtocolRFB && options.Protocol != ProtocolRDP {
		return nil, E.New("unknown protocol ", options.Protocol)
	}
	if options.Platform < PlatformUnknown || options.Platform > PlatformPC {
		return nil, E.New("unknown platform ", options.Platform)
	}
	if options.UpdateRate < 0 {
		return nil, E.New("invalid update rate ", options.UpdateRate, "; it must not be negative")
	}
	return &Session{
		options:          *options,
		handler:          handler,
		prompts:          make(map[int64]chan int32),
		done:             make(chan struct{}),
		displayRequested: make(chan struct{}),
	}, nil
}

type remote interface {
	Run() error
	Close() error
	Abort() error
	serverInfo() ServerInfo
	statistics(statistics *Statistics)
	apply(setup sessionSetup)
	setVisible(visible bool) error
	setKeepsAwake(enabled bool) error

	SetFramebuffer(framebuffer *bgra.Image) error
	SetVirtualDisplay(width, height int, density float64, maximumWidth, maximumHeight int) error
	RequestRefresh() error

	SendPointer(x, y int, buttons uint8, clickCount int) error
	SendScroll(x, y int, deltaX, deltaY float64) error
	SendKey(keysym uint32, down bool) error
	SendKeyCode(keyCode uint16, keyboardType int32, keysym uint32, down bool) error
	SendText(text string) error
	SendTouches(touches []Touch) error

	SetClipboard(clipboard Clipboard) error
	SetClipboardSync(clipboard Clipboard) error
	PasteClipboard(clipboard Clipboard) error
	SetSharedClipboard(enabled bool) error
	RequestClipboard() error
}

type rfbRemote struct {
	*rfb.Client
	session *Session
}

func (r rfbRemote) serverInfo() ServerInfo {
	info := newServerInfo(r.Info(), r.session.options.Platform)
	width, height := r.FramebufferSize()
	info.Width, info.Height = int32(width), int32(height)
	info.SupportsTouch = r.TouchAvailable()
	info.ViaProxyTunnel = r.ViaProxyTunnel()
	info.setSystemCommands(r.SystemCommands())
	return info
}

func (r rfbRemote) apply(setup sessionSetup) {
	info := r.serverInfo()
	if display := setup.display; display != nil && info.SupportsVirtualDisplay {
		err := r.Client.SetVirtualDisplay(int(display.width), int(display.height), display.density, int(display.maximumWidth), int(display.maximumHeight))
		if err != nil {
			r.Logger().Warn("apply the virtual display requested before connecting", "error", err)
		}
	}
	var resolvedOffer *media.OfferOptions
	if setup.highPerformance != nil && info.SupportsHighPerformance && r.MediaStream() == nil {
		offer := resolveOfferForProxyTunnel(*setup.highPerformance, r.ViaProxyTunnel())
		resolvedOffer = &offer
	}
	if setup.hdr != nil && info.SupportsVirtualDisplay && shouldApplySetupHDR(*setup.hdr, resolvedOffer) {
		err := r.SetHDR(*setup.hdr)
		if err != nil {
			r.Logger().Warn("apply the HDR setting made before connecting", "error", err)
		}
	}
	if setup.quality != nil {
		err := r.SetQuality(*setup.quality)
		if err != nil {
			r.Logger().Warn("apply the quality chosen before connecting", "error", err)
		}
	}
	if resolvedOffer != nil {
		err := r.session.startMediaStream(r.Client, *resolvedOffer)
		if err != nil {
			r.session.handler.OnMediaStopped(classifyMediaError(err))
		}
	}
	if setup.updateRate != nil && !r.session.options.FileTransferOnly {
		err := r.SetUpdateInterval(updateInterval(*setup.updateRate))
		if err != nil {
			r.Logger().Warn("apply the update rate set before connecting", "error", err)
		}
	}
	if setup.keepsAwake != nil {
		r.SetKeepsAwake(*setup.keepsAwake)
	}
}

func (r rfbRemote) setVisible(bool) error {
	return nil
}

func (r rfbRemote) setKeepsAwake(enabled bool) error {
	r.SetKeepsAwake(enabled)
	return nil
}

func (r rfbRemote) SendKeyCode(keyCode uint16, keyboardType int32, keysym uint32, down bool) error {
	return r.Client.SendKeyCode(keyCode, rfb.KeyboardType(keyboardType), keysym, down)
}

func (r rfbRemote) SendTouches(touches []Touch) error {
	return r.Client.SendTouches(common.Map(touches, func(touch Touch) rfb.Touch {
		return rfb.Touch{ID: touch.ID, Phase: rfb.TouchPhase(touch.Phase), X: int(touch.X), Y: int(touch.Y)}
	}))
}

func (r rfbRemote) SetClipboard(clipboard Clipboard) error {
	err := r.Client.SetClipboardSync(clipboard.toRFB())
	if errors.Is(err, rfb.ErrClipboardSuperseded) {
		return nil
	}
	return err
}

func (r rfbRemote) SetClipboardSync(clipboard Clipboard) error {
	return r.Client.SetClipboardSync(clipboard.toRFB())
}

func (r rfbRemote) PasteClipboard(clipboard Clipboard) error {
	return r.Paste(clipboard.toRFB(), r.serverInfo().Platform == PlatformMac)
}

func (s *Session) Connect() error {
	var dial func(ctx context.Context) (remote, error)
	switch s.options.Protocol {
	case ProtocolRDP:
		options, err := rdpOptions(&s.options, s.handler.OnServerCertificate)
		if err != nil {
			return err
		}
		options.Display = func(ctx context.Context) (int, int, int, error) {
			if s.options.FileTransferOnly {
				return 0, 0, 0, nil
			}
			err := s.waitForDisplay(ctx)
			if err != nil {
				return 0, 0, 0, err
			}
			s.access.Lock()
			display := s.setup.display
			s.setup.display = nil
			s.access.Unlock()
			if display == nil {
				return 0, 0, 0, nil
			}
			width, height, scale := rdpLayout(int(display.width), int(display.height), display.density)
			return width, height, scale, nil
		}
		dial = func(ctx context.Context) (remote, error) {
			dialOptions := options
			dialOptions.Address = net.JoinHostPort(resolveDialHost(ctx, s.options.Host), strconv.Itoa(int(s.options.Port)))
			client, err := rdp.Dial(ctx, dialOptions, &rdpSessionEvents{session: s})
			if err != nil {
				return nil, err
			}
			return &rdpRemote{Client: client, logger: options.Logger}, nil
		}
	default:
		options, err := rfbOptions(&s.options, s.handler.OnServerCertificate)
		if err != nil {
			return err
		}
		dial = func(ctx context.Context) (remote, error) {
			dialHost := resolveDialHost(ctx, s.options.Host)
			dialOptions := options
			prepareWith := func(onSetupTaken func()) func(*rfb.Client) error {
				return func(client *rfb.Client) error {
					connected := rfbRemote{Client: client, session: s}
					if connected.serverInfo().SupportsVirtualDisplay {
						err := s.waitForDisplay(ctx)
						if err != nil {
							return err
						}
					}
					setup := s.takeSetup()
					if onSetupTaken != nil {
						onSetupTaken()
					}
					connected.apply(setup)
					return nil
				}
			}
			dialOptions.Prepare = prepareWith(nil)
			if s.options.RelayEnabled && s.options.RelayRFBPort > 0 && s.options.RelayRFBPort != s.options.Port {
				return s.dialRFBWithRelayHappyEyeballs(ctx, dialHost, dialOptions)
			}
			dialOptions.Address = net.JoinHostPort(dialHost, strconv.Itoa(int(s.options.Port)))
			client, err := rfbDial(ctx, dialOptions, &sessionEvents{session: s})
			if err != nil {
				return nil, err
			}
			return rfbRemote{Client: client, session: s}, nil
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.access.Lock()
	s.cancel = cancel
	s.access.Unlock()
	go s.run(ctx, dial)
	return nil
}

const (
	relayRFBDialTimeout  = 2500 * time.Millisecond
	directRFBDialTimeout = 8 * time.Second
)

var (
	relayRFBStaggerDelay = 500 * time.Millisecond
	rfbDial              = rfb.Dial
)

// dialRFBWithRelayHappyEyeballs dials the Plan A RFB proxy (:5901) immediately
// and, if it has not entered Prepare within relayRFBStaggerDelay (150ms), starts
// the direct RFB (:5900) dial in parallel. Whichever enters Prepare first claims
// s.setup and cancels the other leg; once relay enters Prepare (P1-2), direct
// fallback is strictly forbidden.
func (s *Session) dialRFBWithRelayHappyEyeballs(ctx context.Context, dialHost string, dialOptions rfb.Options) (remote, error) {
	const (
		winnerNone   = 0
		winnerRelay  = 1
		winnerDirect = 2
	)

	relayCtx, relayCancel := context.WithCancel(ctx)
	directCtx, directCancel := context.WithCancel(ctx)
	defer relayCancel()
	defer directCancel()

	var (
		mu            sync.Mutex
		winner        int
		relayPrepared bool
	)

	claimWinner := func(leg int) bool {
		mu.Lock()
		if winner != winnerNone {
			won := winner == leg
			mu.Unlock()
			return won
		}
		winner = leg
		if leg == winnerRelay {
			relayPrepared = true
		} else {
			s.relayDisabledForSession.Store(true)
		}
		mu.Unlock()
		if leg == winnerRelay {
			directCancel()
		} else {
			relayCancel()
		}
		return true
	}

	makePrepare := func(leg int) func(*rfb.Client) error {
		return func(client *rfb.Client) error {
			if !claimWinner(leg) {
				return context.Canceled
			}
			connected := rfbRemote{Client: client, session: s}
			if connected.serverInfo().SupportsVirtualDisplay {
				if err := s.waitForDisplay(ctx); err != nil {
					return err
				}
			}
			setup := s.takeSetup()
			connected.apply(setup)
			return nil
		}
	}

	type dialResult struct {
		client *rfb.Client
		err    error
	}
	relayCh := make(chan dialResult, 1)
	directCh := make(chan dialResult, 1)

	relayDialOptions := dialOptions
	relayDialOptions.Address = net.JoinHostPort(dialHost, strconv.Itoa(int(s.options.RelayRFBPort)))
	relayDialOptions.DialTimeout = relayRFBDialTimeout
	relayDialOptions.Prepare = makePrepare(winnerRelay)
	go func() {
		client, err := rfbDial(relayCtx, relayDialOptions, &sessionEvents{session: s})
		relayCh <- dialResult{client: client, err: err}
	}()

	directStarted := false
	startDirect := func() {
		if directStarted {
			return
		}
		mu.Lock()
		alreadyWon := winner != winnerNone
		mu.Unlock()
		if alreadyWon {
			return
		}
		directStarted = true
		directDialOptions := dialOptions
		directDialOptions.Address = net.JoinHostPort(dialHost, strconv.Itoa(int(s.options.Port)))
		directDialOptions.Prepare = makePrepare(winnerDirect)
		go func() {
			client, err := rfbDial(directCtx, directDialOptions, &sessionEvents{session: s})
			directCh <- dialResult{client: client, err: err}
		}()
	}

	abortLoser := func(ch <-chan dialResult, started, done bool) {
		if !started || done {
			return
		}
		go func() {
			res := <-ch
			if res.client != nil {
				_ = res.client.Abort()
			}
		}()
	}

	staggerTimer := time.NewTimer(relayRFBStaggerDelay)
	defer staggerTimer.Stop()
	staggerC := staggerTimer.C

	var (
		relayDone  bool
		directDone bool
		directRes  dialResult
	)
	rCh := (<-chan dialResult)(relayCh)
	dCh := (<-chan dialResult)(directCh)

	for {
		select {
		case <-staggerC:
			staggerC = nil
			startDirect()

		case res := <-rCh:
			relayDone = true
			rCh = nil
			staggerTimer.Stop()
			staggerC = nil

			if res.err == nil && res.client != nil {
				if claimWinner(winnerRelay) {
					abortLoser(directCh, directStarted, directDone)
					return rfbRemote{Client: res.client, session: s}, nil
				}
				_ = res.client.Abort()
				continue
			}

			mu.Lock()
			w := winner
			rp := relayPrepared
			mu.Unlock()
			if rp {
				abortLoser(directCh, directStarted, directDone)
				s.clearHighPerformance()
				return nil, res.err
			}
			if w == winnerDirect {
				if directDone {
					if directRes.err == nil && directRes.client != nil {
						return rfbRemote{Client: directRes.client, session: s}, nil
					}
					return nil, directRes.err
				}
				continue
			}
			if ctx.Err() != nil || !isRelayFallbackDialError(res.err) {
				directCancel()
				abortLoser(directCh, directStarted, directDone)
				return nil, res.err
			}
			dialOptions.Logger.Warn("libsharing: plan-a relay RFB proxy unavailable, falling back to direct RFB",
				"relayPort", s.options.RelayRFBPort, "directPort", s.options.Port, "error", res.err)
			s.relayDisabledForSession.Store(true)
			if !directStarted {
				startDirect()
			} else if directDone {
				return nil, directRes.err
			}

		case res := <-dCh:
			directDone = true
			directRes = res
			dCh = nil

			if res.err == nil && res.client != nil {
				if claimWinner(winnerDirect) {
					relayCancel()
					abortLoser(relayCh, true, relayDone)
					dialOptions.Logger.Warn("libsharing: direct RFB won staggered dial over slow plan-a relay",
						"relayPort", s.options.RelayRFBPort, "directPort", s.options.Port)
					return rfbRemote{Client: res.client, session: s}, nil
				}
				_ = res.client.Abort()
				continue
			}

			mu.Lock()
			w := winner
			mu.Unlock()
			if w == winnerDirect {
				relayCancel()
				abortLoser(relayCh, true, relayDone)
				s.clearHighPerformance()
				return nil, res.err
			}
			if relayDone {
				return nil, res.err
			}
		}
	}
}

func (s *Session) clearHighPerformance() {
	s.access.Lock()
	if s.highPerformance != nil {
		s.highPerformance.active.Store(false)
		s.highPerformance = nil
	}
	s.access.Unlock()
}

func isRelayFallbackDialError(err error) bool {
	if err == nil {
		return false
	}
	if E.IsMulti(err,
		context.Canceled,
		rfb.ErrSessionCancelled,
		rfb.ErrAuthenticationFailed,
		rfb.ErrPermissionDenied,
		rfb.ErrUnverifiedServer,
		rfb.ErrServerKeyChanged,
		rfb.ErrUnsupportedServer,
	) {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) || E.IsMulti(err, io.EOF, io.ErrUnexpectedEOF) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr)
}

func verifyFingerprint(trusted string, seen func(fingerprint string), changed error) func(fingerprint string, authenticated bool) error {
	return func(fingerprint string, authenticated bool) error {
		seen(fingerprint)
		if !authenticated && trusted != "" && !strings.EqualFold(fingerprint, trusted) {
			return E.Extend(changed, "fingerprint ", fingerprint, " is not the trusted ", trusted)
		}
		return nil
	}
}

func rfbOptions(o *SessionOptions, seen func(fingerprint string)) (rfb.Options, error) {
	options := rfb.Options{
		Address:              net.JoinHostPort(o.Host, strconv.Itoa(int(o.Port))),
		DialTimeout:          directRFBDialTimeout,
		Username:             o.Username,
		Password:             o.Password,
		ClientName:           o.ClientName,
		AllowUnverifiedLogin: o.AllowUnverifiedLogin,
		VerifyServerKey:      verifyFingerprint(o.TrustedFingerprint, seen, rfb.ErrServerKeyChanged),
		Quality:             rfb.Quality(o.Quality),
		Mode:                rfb.Mode(o.Mode),
		Clipboard:           o.SharedClipboard,
		DecoderMaxPixelRate: o.DecoderMaxPixelRate,
		AutomaticUpdates:    !o.FileTransferOnly,
		FileTransferOnly:    o.FileTransferOnly,
		UpdateInterval:      updateInterval(o.UpdateRate),
		Logger:              newLogger(),
	}
	switch o.LoginType {
	case LoginAccount:
		options.Methods = rfb.AccountMethods(o.Host)
	case LoginRequestControl:
		options.Methods = rfb.AskPermissionMethods
	case LoginRequestObserve:
		options.Methods = rfb.ObserveRequestMethods
	case LoginVNCPassword:
		options.Methods = rfb.PasswordMethods
	case LoginNone:
		options.Methods = rfb.NoPasswordMethods
	default:
		return options, E.New("unknown login type ", o.LoginType)
	}
	if options.Quality < rfb.QualityAdaptive || options.Quality > rfb.QualityLow {
		return options, E.New("unknown quality ", o.Quality, "; it must be ", QualityAdaptive, " to ", QualityLow)
	}
	if options.Mode < rfb.ModeObserve || options.Mode > rfb.ModeExclusiveControl {
		return options, E.New("unknown mode ", o.Mode, "; it must be ", ModeObserve, " to ", ModeExclusiveControl)
	}
	return options, nil
}

func (s *Session) run(ctx context.Context, dial func(ctx context.Context) (remote, error)) {
	connected, err := dial(ctx)
	if err != nil {
		s.finish(err)
		return
	}
	s.access.Lock()
	cancelled := ctx.Err() != nil || s.disconnecting
	if !cancelled {
		s.remote = connected
		s.activeRemote.Store(&remoteHolder{remote: connected})
	}
	late := s.setup
	s.setup = sessionSetup{}
	s.access.Unlock()
	if cancelled {
		_ = connected.Abort()
		_ = connected.Run()
		s.finish(context.Canceled)
		return
	}
	connected.apply(late)
	s.reportServerInfo(connected)
	s.handler.OnStateChanged(StateConnected, ErrorNone, "")
	err = connected.Run()
	if ctx.Err() != nil {
		if code := errorCode(err); code == ErrorNone || code == ErrorNetwork || code == ErrorProtocol {
			err = context.Canceled
		}
	}
	s.finish(err)
}

func (s *Session) reportServerInfo(connected remote) {
	info := connected.serverInfo()
	s.supportsTouch.Store(info.SupportsTouch)
	s.handler.OnServerInfo(info)
}

type sessionSetup struct {
	hdr             *bool
	quality         *rfb.Quality
	display         *virtualDisplay
	highPerformance *pendingHighPerformance
	updateRate      *int32
	visible         *bool
	keepsAwake      *bool
}

type virtualDisplay struct {
	width         int32
	height        int32
	density       float64
	maximumWidth  int32
	maximumHeight int32
}

func (s *Session) pending(keep func(*sessionSetup)) (remote, bool) {
	s.access.Lock()
	defer s.access.Unlock()
	if s.disconnecting {
		return nil, false
	}
	if s.remote == nil && !s.finished {
		keep(&s.setup)
		return nil, true
	}
	return s.remote, false
}

func (s *Session) waitForDisplay(ctx context.Context) error {
	if !s.options.AwaitVirtualDisplay {
		return nil
	}
	s.handler.OnStateChanged(StateAwaitingDisplay, ErrorNone, "")
	select {
	case <-s.displayRequested:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *Session) takeSetup() sessionSetup {
	s.access.Lock()
	defer s.access.Unlock()
	setup := s.setup
	s.setup = sessionSetup{}
	return setup
}

func (s *Session) closeDone() {
	s.doneOnce.Do(func() {
		close(s.done)
	})
}

func (s *Session) finish(err error) {
	s.access.Lock()
	s.finished = true
	s.setup = sessionSetup{}
	s.pendingMediaRestart = nil
	s.lastRunningOffer = nil
	s.remote = nil
	s.activeRemote.Store(nil)
	s.attached = nil
	s.cancelPromptsLocked()
	takenOver := s.takenOver
	s.access.Unlock()
	s.closeDone()
	code, message := classifyError(err)
	switch {
	case takenOver:
		code, message = ErrorTakenOver, ""
	case s.ending.Load() && (code == ErrorNetwork || code == ErrorProtocol):
		code, message = ErrorSessionEnded, ""
	}
	s.handler.OnStateChanged(StateDisconnected, code, message)
}

var errorsDescribedByCode = []error{
	rfb.ErrAuthenticationFailed,
	rdp.ErrAuthenticationFailed,
	rfb.ErrPermissionDenied,
	rdp.ErrRemoteLogonDenied,
	rdp.ErrSessionEnded,
	rdp.ErrSessionReplaced,
}

func classifyError(err error) (int32, string) {
	code := errorCode(err)
	if err == nil || code == ErrorHostNotFound || code == ErrorOwnScreen || slices.Contains(errorsDescribedByCode, err) {
		return code, ""
	}
	return code, err.Error()
}

func errorCode(err error) int32 {
	var ownScreen *ownScreenError
	switch {
	case err == nil:
		return ErrorNone
	case E.IsMulti(err, context.Canceled, rfb.ErrSessionCancelled):
		return ErrorCancelled
	case E.IsMulti(err, rfb.ErrAuthenticationFailed, rdp.ErrAuthenticationFailed):
		return ErrorAuthentication
	case E.IsMulti(err, rfb.ErrPermissionDenied, rdp.ErrRemoteLogonDenied):
		return ErrorPermissionDenied
	case E.IsMulti(err, rfb.ErrUnsupportedServer, rdp.ErrNotRDP, rdp.ErrUnsupportedSecurity):
		return ErrorUnsupportedServer
	case errors.Is(err, rfb.ErrUnverifiedServer):
		return ErrorUnverifiedServer
	case E.IsMulti(err, rdp.ErrCertificateChanged, rfb.ErrServerKeyChanged):
		return ErrorCertificateChanged
	case errors.Is(err, rdp.ErrSessionEnded):
		return ErrorSessionEnded
	case errors.Is(err, rdp.ErrSessionReplaced):
		return ErrorTakenOver
	case errors.As(err, &ownScreen):
		return ErrorOwnScreen
	case E.IsMulti(err, io.EOF, io.ErrUnexpectedEOF):
		return ErrorNetwork
	}
	var dnsError *net.DNSError
	if errors.As(err, &dnsError) && dnsError.IsNotFound {
		return ErrorHostNotFound
	}
	var networkError net.Error
	if errors.As(err, &networkError) {
		return ErrorNetwork
	}
	return ErrorProtocol
}

func (s *Session) cancelPromptsLocked() {
	for _, answer := range s.prompts {
		close(answer)
	}
	clear(s.prompts)
}

var (
	disconnectCloseTimeout = 2500 * time.Millisecond
	abortCloseTimeout      = 200 * time.Millisecond
)

func (s *Session) Disconnect() {
	s.access.Lock()
	if s.finished || s.disconnecting {
		s.access.Unlock()
		return
	}
	s.disconnecting = true
	s.pendingMediaRestart = nil
	s.lastRunningOffer = nil
	cancel, connected := s.cancel, s.remote
	s.activeRemote.Store(nil)
	s.cancelPromptsLocked()
	s.access.Unlock()
	s.closeDone()
	if connected != nil {
		timeout := disconnectCloseTimeout
		go func() {
			timer := time.AfterFunc(timeout, func() {
				_ = connected.Abort()
			})
			_ = connected.Close()
			timer.Stop()
		}()
	} else if cancel != nil {
		cancel()
	}
}

func (s *Session) Abort() {
	s.access.Lock()
	s.disconnecting = true
	s.pendingMediaRestart = nil
	s.lastRunningOffer = nil
	cancel, connected := s.cancel, s.remote
	s.activeRemote.Store(nil)
	s.cancelPromptsLocked()
	s.access.Unlock()
	s.closeDone()
	if cancel != nil {
		cancel()
	}
	if connected != nil {
		timeout := abortCloseTimeout
		go func() {
			timer := time.AfterFunc(timeout, func() {
				_ = connected.Abort()
			})
			_ = connected.Close()
			timer.Stop()
		}()
	}
}

func (s *Session) AttachFramebuffer(address int64, width int32, height int32, bytesPerRow int32) error {
	if address == 0 {
		return E.New("the framebuffer address is null")
	}
	if width <= 0 || height <= 0 || bytesPerRow < width*4 {
		return E.New("invalid framebuffer of ", width, "x", height, " with ", bytesPerRow, " bytes per row")
	}
	length := int(bytesPerRow) * int(height)

	base := *(*unsafe.Pointer)(unsafe.Pointer(&address))
	framebuffer := &bgra.Image{
		Pix:    unsafe.Slice((*byte)(base), length),
		Stride: int(bytesPerRow),
		Width:  int(width),
		Height: int(height),
	}
	s.access.Lock()
	if s.resizing {
		if framebuffer.Width != s.resizeWidth || framebuffer.Height != s.resizeHeight {
			s.access.Unlock()
			return E.New("framebuffer is ", width, "x", height, ", the screen is being resized to ", s.resizeWidth, "x", s.resizeHeight)
		}
		s.attached = framebuffer
		s.access.Unlock()
		return nil
	}
	connected := s.remote
	s.access.Unlock()
	if connected == nil {
		return E.New("not connected")
	}
	return connected.SetFramebuffer(framebuffer)
}

func (s *Session) connectedRemote() (remote, error) {
	if holder := s.activeRemote.Load(); holder != nil {
		return holder.remote, nil
	}
	return nil, E.New("not connected")
}

func (s *Session) connected() (*rfb.Client, error) {
	connected, err := s.connectedRemote()
	if err != nil {
		return nil, err
	}
	return rfbClient(connected)
}

func rfbClient(connected remote) (*rfb.Client, error) {
	if connected == nil {
		return nil, E.New("not connected")
	}
	client, isRFB := connected.(rfbRemote)
	if !isRFB {
		return nil, E.New("not supported over RDP")
	}
	return client.Client, nil
}

func (s *Session) SendPointer(x int32, y int32, buttons int32, clickCount int32) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SendPointer(int(x), int(y), uint8(buttons), int(clickCount))
}

func (s *Session) SendScroll(x int32, y int32, deltaX float64, deltaY float64) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SendScroll(int(x), int(y), deltaX, deltaY)
}

func (s *Session) SendKey(keysym int32, down bool) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SendKey(uint32(keysym), down)
}

func (s *Session) SendKeyCode(keyCode int32, keyboardType int32, keysym int32, down bool) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SendKeyCode(uint16(keyCode), keyboardType, uint32(keysym), down)
}

const (
	TouchPhaseBegan     = int32(rdp.TouchBegan)
	TouchPhaseMoved     = int32(rdp.TouchMoved)
	TouchPhaseEnded     = int32(rdp.TouchEnded)
	TouchPhaseCancelled = int32(rdp.TouchCancelled)
)

type Touch struct {
	ID    int64
	Phase int32
	X     int32
	Y     int32
}

func (s *Session) SendTouches(touches []Touch) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SendTouches(touches)
}

func (s *Session) SendText(text string) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SendText(text)
}

func (s *Session) PasteText(text string) error {
	client, err := s.connected()
	if err != nil {
		return err
	}
	return client.PasteText(text)
}

func (s *Session) PasteClipboard(clipboard Clipboard) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.PasteClipboard(clipboard)
}

func (s *Session) SetClipboard(clipboard Clipboard) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SetClipboard(clipboard)
}

// SetClipboardSync sends the clipboard and waits for the wire write to complete
// before returning (without synthesizing a paste shortcut). Used before a
// caller-issued Cmd+V so large (>64 KiB) RFB pasteboards cannot be overtaken
// by the paste shortcut on the wire.
func (s *Session) SetClipboardSync(clipboard Clipboard) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SetClipboardSync(clipboard)
}

func (s *Session) SetSharedClipboard(enabled bool) error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.SetSharedClipboard(enabled)
}

func (s *Session) RequestClipboard() error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.RequestClipboard()
}

func (s *Session) SetMode(mode int32) error {
	if rfb.Mode(mode) < rfb.ModeObserve || rfb.Mode(mode) > rfb.ModeExclusiveControl {
		return E.New("unknown mode ", mode, "; it must be ", ModeObserve, " to ", ModeExclusiveControl)
	}
	client, err := s.connected()
	if err != nil {
		return err
	}
	return client.SetMode(rfb.Mode(mode))
}

func (s *Session) SelectDisplay(displayID int64) error {
	client, err := s.connected()
	if err != nil {
		return err
	}
	return client.SelectDisplay(uint32(displayID))
}

func (s *Session) SetQuality(quality int32) error {
	if rfb.Quality(quality) < rfb.QualityAdaptive || rfb.Quality(quality) > rfb.QualityLow {
		return E.New("unknown quality ", quality, "; it must be ", QualityAdaptive, " to ", QualityLow)
	}
	if s.options.Protocol != ProtocolRFB {
		return E.New("the quality is not adjustable over RDP")
	}
	value := rfb.Quality(quality)
	connected, kept := s.pending(func(setup *sessionSetup) {
		setup.quality = &value
	})
	if kept {
		return nil
	}
	client, err := rfbClient(connected)
	if err != nil {
		return err
	}
	return client.SetQuality(value)
}

func (s *Session) SetUpdateRate(rate int32) error {
	if rate < 0 {
		return E.New("invalid update rate ", rate, "; it must not be negative")
	}
	if s.options.Protocol != ProtocolRFB {
		return E.New("the update rate is not adjustable over RDP")
	}
	connected, kept := s.pending(func(setup *sessionSetup) {
		setup.updateRate = &rate
	})
	if kept {
		return nil
	}
	client, err := rfbClient(connected)
	if err != nil {
		return err
	}
	return client.SetUpdateInterval(updateInterval(rate))
}

func updateInterval(rate int32) time.Duration {
	if rate <= 0 {
		return 0
	}
	return time.Second / time.Duration(rate)
}

func (s *Session) SetVirtualDisplay(width int32, height int32, density float64, maximumWidth int32, maximumHeight int32) error {
	var err error
	switch s.options.Protocol {
	case ProtocolRDP:
		if width <= 0 || height <= 0 || !(density > 0) || math.IsInf(density, 1) {
			err = E.New("rdp: display of ", width, "x", height, " points at density ", density)
		}
	default:
		err = rfb.CheckVirtualDisplay(int(width), int(height), density)
	}
	if err != nil {
		return err
	}
	client, kept := s.pending(func(setup *sessionSetup) {
		setup.display = &virtualDisplay{width: width, height: height, density: density, maximumWidth: maximumWidth, maximumHeight: maximumHeight}
		select {
		case <-s.displayRequested:
		default:
			close(s.displayRequested)
		}
	})
	if kept {
		return nil
	}
	if client == nil {
		return E.New("not connected")
	}
	return client.SetVirtualDisplay(int(width), int(height), density, int(maximumWidth), int(maximumHeight))
}

func (s *Session) DisplayWidthMultiple() int32 {
	if s.options.Protocol == ProtocolRDP {
		return rdp.DisplayWidthMultiple
	}
	return 1
}

func (s *Session) SetVisible(visible bool) error {
	connected, kept := s.pending(func(setup *sessionSetup) {
		setup.visible = &visible
	})
	if kept {
		return nil
	}
	if connected == nil {
		return E.New("not connected")
	}
	return connected.setVisible(visible)
}

func (s *Session) SetKeepsAwake(enabled bool) error {
	connected, kept := s.pending(func(setup *sessionSetup) {
		setup.keepsAwake = &enabled
	})
	if kept {
		return nil
	}
	if connected == nil {
		return E.New("not connected")
	}
	return connected.setKeepsAwake(enabled)
}

func (s *Session) SelectKeyboardSource(sourceID string) error {
	client, err := s.connected()
	if err != nil {
		return err
	}
	return client.SelectKeyboardSource(sourceID)
}

func (s *Session) RequestRefresh() error {
	client, err := s.connectedRemote()
	if err != nil {
		return err
	}
	return client.RequestRefresh()
}

func (s *Session) AnswerPrompt(promptID int64, answer int32) error {
	s.access.Lock()
	channel, found := s.prompts[promptID]
	delete(s.prompts, promptID)
	s.access.Unlock()
	if !found {
		return E.New("no prompt ", promptID, " is waiting for an answer")
	}
	channel <- answer
	return nil
}

type sessionEvents struct {
	session      *Session
	dirtyRectBuf []byte
}

func (e *sessionEvents) StateChanged(state rfb.State) {
	switch state {
	case rfb.StateConnecting:
		e.session.handler.OnStateChanged(StateConnecting, ErrorNone, "")
	case rfb.StateAuthenticating:
		e.session.handler.OnStateChanged(StateAuthenticating, ErrorNone, "")
	case rfb.StateWaitingForApproval:
		e.session.handler.OnStateChanged(StateWaitingForApproval, ErrorNone, "")
	case rfb.StateChoosingSession:
		e.session.handler.OnStateChanged(StateChoosingSession, ErrorNone, "")
	}
}

func (e *sessionEvents) ResizeFramebuffer(width, height int) (*bgra.Image, error) {
	return e.session.resizeFramebuffer(width, height)
}

func (s *Session) resizeFramebuffer(width, height int) (*bgra.Image, error) {
	s.access.Lock()
	s.resizing = true
	s.resizeWidth, s.resizeHeight = width, height
	s.attached = nil
	s.access.Unlock()
	s.handler.OnFramebufferResize(int32(width), int32(height))
	s.access.Lock()
	framebuffer, disconnecting := s.attached, s.disconnecting
	s.resizing = false
	s.attached = nil
	s.access.Unlock()

	if framebuffer == nil && !disconnecting {
		return nil, E.New("no ", width, "x", height, " framebuffer was attached during OnFramebufferResize")
	}
	return framebuffer, nil
}

func (e *sessionEvents) FramebufferUpdated(update rfb.Update) {
	largest := update.Largest
	if !largest.Empty() {
		e.session.pictureEncoding.Store(int64(largest.Encoding) + 1)
	}
	dirty := update.Dirty
	dirtyRects := packDirtyRects(e.dirtyRectBuf, update.DirtyRects)
	e.dirtyRectBuf = dirtyRects
	// Callers may retain the callback value, so hand them an independent snapshot.
	if dirtyRects != nil {
		dirtyRects = slices.Clone(dirtyRects)
	}
	if cap(e.dirtyRectBuf) > 64<<10 {
		e.dirtyRectBuf = nil
	}
	e.session.handler.OnFramebufferUpdate(FramebufferUpdate{
		X:          int32(dirty.X),
		Y:          int32(dirty.Y),
		Width:      int32(dirty.Width),
		Height:     int32(dirty.Height),
		DirtyRects: dirtyRects,
	})
}

func (e *sessionEvents) CursorChanged(cursor *rfb.Cursor) {
	e.session.handler.OnCursorImage(newCursorImage(&cursor.Cursor))
}

func newCursorImage(cursor *bgra.Cursor) *CursorImage {
	return &CursorImage{
		Width:    int32(cursor.Width),
		Height:   int32(cursor.Height),
		HotspotX: int32(cursor.HotspotX),
		HotspotY: int32(cursor.HotspotY),
		Pixels:   cursor.Pixels,
		Invert:   cursor.Invert,
	}
}

func (e *sessionEvents) CursorMoved(x, y int) {
	e.session.handler.OnCursorPosition(int32(x), int32(y))
}

func (e *sessionEvents) DisplaysChanged(layout *rfb.DisplayLayout) {
	e.session.handler.OnDisplays(newDisplayList(layout))
	connected, err := e.session.connectedRemote()
	if err != nil {
		return
	}
	if connected.serverInfo().SupportsTouch != e.session.supportsTouch.Load() {
		e.session.reportServerInfo(connected)
	}
}

func (e *sessionEvents) ClipboardReceived(clipboard *rfb.Clipboard) {
	e.session.handler.OnClipboard(newClipboard(clipboard))
}

func (e *sessionEvents) ClipboardFailed(problem rfb.ClipboardProblem, err error) {
	e.session.handler.OnClipboardProblem(int32(problem), err.Error())
}

func (e *sessionEvents) Bell() {
	e.session.handler.OnBell()
}

func (e *sessionEvents) KeyboardSourceChanged(source rfb.KeyboardSource) {
	e.session.handler.OnKeyboardSource(source.ID, int64(source.Flags), source.SecureInput)
}

func (e *sessionEvents) StatusReceived(status rfb.Status) {
	switch status {
	case rfb.StatusSessionEnding:
		e.session.ending.Store(true)
		e.session.handler.OnAppleStatus(int32(status), status.String())
	case rfb.StatusDisplaysSleep, rfb.StatusDisplaysWake, rfb.StatusConnectionPaused, rfb.StatusConnectionResumed, rfb.StatusUserSessionChanged:
		e.session.handler.OnAppleStatus(int32(status), status.String())
	case rfb.StatusControlAllowed, rfb.StatusObserveOnly, rfb.StatusPointerHidden, rfb.StatusPointerShown:
		e.session.handler.OnStatus(int32(status))
	case rfb.StatusPasteboardChanged, rfb.StatusPasteboardNeedsData, rfb.StatusHeartbeat, rfb.StatusBusyCursorStart, rfb.StatusBusyCursorEnd:
		// Skip noisy heartbeat, pasteboard, and cursor status codes.
	default:
		e.session.handler.OnAppleStatus(int32(status), status.String())
	}
}

func (e *sessionEvents) DeviceInfoReceived(info rfb.DeviceInfo) {
	e.session.handler.OnDeviceInfo(info.Model, info.DeviceColor, info.EnclosureColor)
}

func (e *sessionEvents) RemoteDragChanged(drag *rfb.RemoteDrag) {
	if drag == nil {
		e.session.handler.OnRemoteDrag(nil)
		return
	}
	e.session.handler.OnRemoteDrag(&RemoteDrag{
		Image: drag.Image,
		Items: common.Map(drag.Items, func(item rfb.RemoteDragItem) RemoteDragItem {
			return RemoteDragItem(item)
		}),
	})
}

func (e *sessionEvents) DropDestinationReceived(id uint32, path string) {
	e.session.handler.OnDropDestination(int64(id), path)
}

func (e *sessionEvents) ChooseSession(request rfb.SessionRequest) (rfb.SessionChoice, error) {
	s := e.session
	prompt := Prompt{ConsoleUser: request.ConsoleUser}
	for _, choice := range request.Choices {
		switch choice {
		case rfb.SessionShareConsole:
			prompt.AllowsShareConsole = true
		case rfb.SessionOwn:
			prompt.AllowsOwnSession = true
		}
	}
	answer := make(chan int32, 1)
	s.access.Lock()
	if s.disconnecting {
		s.access.Unlock()
		return rfb.SessionCancel, rfb.ErrSessionCancelled
	}
	s.nextPrompt++
	prompt.PromptID = s.nextPrompt
	s.prompts[prompt.PromptID] = answer
	s.access.Unlock()
	s.handler.OnPrompt(prompt)
	choice, open := <-answer
	if !open {
		return rfb.SessionCancel, rfb.ErrSessionCancelled
	}
	switch choice {
	case SessionChoiceShareConsole:
		return rfb.SessionShareConsole, nil
	case SessionChoiceOwnSession:
		return rfb.SessionOwn, nil
	default:
		return rfb.SessionCancel, rfb.ErrSessionCancelled
	}
}
