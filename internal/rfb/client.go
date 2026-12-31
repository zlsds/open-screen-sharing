package rfb

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"log/slog"
	"math"
	"net"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/dirtyregion"
	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/filecopy"
	E "github.com/sagernet/sing/common/exceptions"
)

type State int

const (
	StateConnecting State = iota
	StateAuthenticating
	StateWaitingForApproval
	StateChoosingSession
	StateConnected
	StateClosed
)

func (s State) String() string {
	switch s {
	case StateConnecting:
		return "connecting"
	case StateAuthenticating:
		return "authenticating"
	case StateWaitingForApproval:
		return "waiting-for-approval"
	case StateChoosingSession:
		return "choosing-session"
	case StateConnected:
		return "connected"
	case StateClosed:
		return "closed"
	default:
		return fmt.Sprint("state(", int(s), ")")
	}
}

type Handler interface {
	StateChanged(state State)
	ResizeFramebuffer(width, height int) (*bgra.Image, error)
	FramebufferUpdated(update Update)
	CursorChanged(cursor *Cursor)
	CursorMoved(x, y int)
	DisplaysChanged(layout *DisplayLayout)
	ClipboardReceived(clipboard *Clipboard)
	ClipboardFailed(problem ClipboardProblem, err error)
	Bell()
	KeyboardSourceChanged(source KeyboardSource)
	StatusReceived(status Status)
	DeviceInfoReceived(info DeviceInfo)
	RemoteDragChanged(drag *RemoteDrag)
	DropDestinationReceived(id uint32, path string)
	SystemCommandsChanged(commands []SystemCommand)
	Accessibility(feature, message, replyTo uint32, data []byte)
	ChooseSession(request SessionRequest) (SessionChoice, error)
}

type Update struct {
	Dirty      Rectangle
	DirtyRects []image.Rectangle
	Largest    Rectangle
}

type Client struct {
	options   Options
	handler   Handler
	logger    *slog.Logger
	conn      net.Conn
	stream    *stream
	outbox    *outbox.Outbox
	writer    *outbox.Writer
	info      ServerInfo
	wrapKey   [16]byte
	wrapBlock cipher.Block
	ctx       context.Context
	cancel    context.CancelCauseFunc

	decoders        decoders
	dirty           dirtyregion.Region
	cursors         map[uint32]*Cursor
	pendingRekey    bool
	rekeyKeys       recordKeys
	recordEncoderMu sync.Mutex
	recordEncoder   *recordEncoder
	running         bool

	framebufferAccess sync.Mutex
	framebuffer       *bgra.Image
	width             int
	height            int
	size              atomic.Uint64

	mediaLifecycle    sync.Mutex
	access            sync.Mutex
	mode              Mode
	quality           Quality
	mediaStream       bool
	mediaStopping     bool
	preparing         bool
	sharedClipboard   bool
	autoPasteboard    autoPasteboardSubscription
	media             *mediaSession
	fileCopy          *filecopy.Manager
	pushing           bool
	downloading       bool
	updateInterval    time.Duration
	scale             float64
	buttons           uint8
	heldKeys          map[uint32]bool
	scrollRemainderX  float64
	scrollRemainderY  float64
	layout            *DisplayLayout
	clipboardEcho     uint32
	clipboardGen      atomic.Uint64
	localClipboardGen atomic.Uint64
	virtualDisplay    *virtualDisplayRequest
	heldDisplay       []heldDisplayChange
	hdr               bool
	mediaStarted      bool
	gestures          gestureState
	touch             touchState
	keyboard          keyboardState
	clipboardSend     clipboardSendState
	clipboardRecv     clipboardRecvState
	keepsAwake        bool

	lastUpdate     atomic.Int64
	lastInput      atomic.Int64
	pixelsReceived atomic.Bool
	inputReady     bool
	heldInput      [][]byte
	heldMotion     bool

	closeOnce      sync.Once
	appleCloseOnce sync.Once
	closed         atomic.Bool
	writerDone     chan struct{}
	writerError    error
}

func Dial(ctx context.Context, options Options, handler Handler) (*Client, error) {
	logger := options.Logger
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	if options.ClientName == "" {
		options.ClientName = options.Username
	}
	lifetime, cancelLifetime := context.WithCancelCause(context.Background())
	client := &Client{
		ctx:             lifetime,
		cancel:          cancelLifetime,
		options:         options,
		handler:         handler,
		logger:          logger,
		cursors:         make(map[uint32]*Cursor),
		mode:            options.Mode,
		quality:         options.Quality,
		scale:           1,
		updateInterval:  options.UpdateInterval,
		sharedClipboard: options.Clipboard,
		writerDone:      make(chan struct{}),
	}
	handler.StateChanged(StateConnecting)
	err := connect(ctx, &client.options, logger, func(h *handshake) error {
		client.conn = h.conn
		return client.setup(h)
	})
	if err != nil {
		cancelLifetime(err)
		if client.outbox != nil {
			client.outbox.Abort(err)
		}
		client.abandonMedia()
		return nil, err
	}
	return client, nil
}

func (c *Client) abandonMedia() {
	closedAt := time.Now()
	c.access.Lock()
	session := c.media
	c.media = nil
	c.access.Unlock()
	if session != nil {
		session.suppressStopped.Store(true)
		session.stream.Drain(closedAt)
		_ = session.stream.Close()
	}
}

func (c *Client) setup(h *handshake) error {
	err := h.negotiateVersion()
	if err != nil {
		return err
	}
	c.handler.StateChanged(StateAuthenticating)
	h.selected = func(securityType SecurityType) {
		if securityType == SecurityAskControl || securityType == SecurityAskObserve {
			c.handler.StateChanged(StateWaitingForApproval)
		}
	}
	err = h.authenticate()
	if err != nil {
		return err
	}
	err = h.initialize()
	if err != nil {
		return err
	}
	c.info = h.info
	c.stream = h.stream
	c.writer = h.writer
	c.setWrapKey(h.wrapKey)
	_, err = c.resizeLocked(c.info.Width, c.info.Height)
	if err != nil {
		return err
	}
	if c.info.Dialect == DialectApple && c.info.Flags&ServerFlagSessionSelect != 0 {
		err = c.selectSession()
		if err != nil {
			return err
		}
	}
	c.outbox = outbox.New()
	if c.info.Dialect == DialectApple {
		err = c.startApple()
	} else {
		err = c.startStandard()
	}
	if err != nil {
		return err
	}
	go func() {
		c.writerError = c.writer.Run(c.ctx, c.outbox)
		if c.writerError != nil {
			c.conn.Close()
		}
		close(c.writerDone)
	}()
	c.handler.StateChanged(StateConnected)
	return nil
}

func (c *Client) Info() ServerInfo {
	return c.info
}

func (c *Client) Logger() *slog.Logger {
	return c.logger
}

func (c *Client) ViaProxyTunnel() bool {
	return isProxyTunnelConn(c.conn)
}

func (c *Client) startApple() error {
	if _, key := c.wrapCipher(); key == [16]byte{} {
		return E.New("rfb: security type ", c.info.SecurityType, " left no key for the record layer")
	}
	err := c.prepare()
	if err != nil {
		return err
	}
	var prelude []byte
	prelude = append(prelude, viewerInfoMessage()...)
	prelude = append(prelude, setModeMessage(c.mode)...)
	if c.options.Clipboard {
		prelude = append(prelude, autoPasteboardMessage(true)...)
	}
	prelude = append(prelude, 0x12, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 1)
	// ScreenSharing configures the session in plain text after the first
	// SetEncryption and sends the second only after the server's keys arrive.
	// screensharingd holds those keys while its displays sleep, and its
	// SetEncodings handler declares user activity to wake them
	// (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
	// -[SSSession stConfigureSession] 0x1cc05fc10..0x1cc060590, _HandleFramebufferUpdate 0x1cc1511c4..0x1cc151e60;
	// screensharingd 756.36.5.2, SendFrameBuffer 0x100021a5c..0x100021ae8, HandleSetEncodingsMessage 0x1000386b0).
	err = c.writer.Write(append([][]byte{prelude}, c.firstMessages()...))
	if err != nil {
		return err
	}
	if c.options.Clipboard {
		c.access.Lock()
		c.autoPasteboard.subscribed = true
		c.access.Unlock()
	}
	c.pendingRekey = true
	for c.pendingRekey {
		err = c.receiveMessage()
		if err != nil {
			return E.Cause(err, "wait for the record layer")
		}
	}
	err = c.writer.Write([][]byte{{0x12, 0, 0, 2, 0, 1, 0, 0}})
	if err != nil {
		return err
	}
	encoder := &recordEncoder{}
	err = encoder.rekey(c.rekeyKeys)
	if err != nil {
		return err
	}
	c.recordEncoderMu.Lock()
	c.recordEncoder = encoder
	c.recordEncoderMu.Unlock()
	c.writer.SetEncoder(c.encodeRecord)
	c.logger.Debug("record layer active")
	if err := c.releaseInput(); err != nil {
		return err
	}
	return nil
}

func (c *Client) firstMessages() [][]byte {
	var messages [][]byte
	messages = append(messages, setPixelFormatMessage(pixelFormatBGRA))
	// ScreenSharing sends the virtual display configuration before SetEncodings
	// (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
	// -[SSSession stConfigureSession] 0x1cc060514..0x1cc060590,
	// -[SSSession stConfigureVirtualDisplaysWithDimensions:] 0x1cc0da478).
	// When High Performance media is requested and supported by the server, keep
	// display changes held until media negotiation completes (or first frame
	// fallback) to avoid screensharingd's synchronous display reconfiguration
	// deadlock before Pro Mode activates.
	c.access.Lock()
	if !c.holdsDisplayChangesLocked() && len(c.heldDisplay) > 0 {
		held := c.heldDisplay
		c.heldDisplay = nil
		for _, change := range held {
			messages = append(messages, change.message)
		}
	}
	c.access.Unlock()
	messages = append(messages, setEncodingsMessage(c.encodings()))
	c.pushing = c.options.AutomaticUpdates && c.info.Accepts(0x09)
	if c.options.FileTransferOnly {
		return messages
	}
	return append(messages, c.updateRequests(c.info.Width, c.info.Height)...)
}

func (c *Client) prepare() error {
	if c.options.Prepare == nil {
		return nil
	}
	c.access.Lock()
	c.preparing = true
	c.access.Unlock()
	err := c.options.Prepare(c)
	c.access.Lock()
	c.preparing = false
	if err != nil {
		c.heldDisplay = nil
	}
	c.access.Unlock()
	return err
}

func (c *Client) startStandard() error {
	c.inputReady = true
	messages := [][]byte{
		setPixelFormatMessage(pixelFormatBGRA),
		setEncodingsMessage(c.encodings()),
	}
	if !c.options.FileTransferOnly {
		messages = append(messages, framebufferUpdateRequestMessage(false, c.info.Width, c.info.Height))
	}
	return c.writer.Write(messages)
}

func (c *Client) encodings() []Encoding {
	c.access.Lock()
	quality, mediaStream := c.quality, c.mediaStream
	c.access.Unlock()
	if c.info.Dialect != DialectApple {
		return append(slices.Clone(standardPictureEncodings), standardMetadataEncodings...)
	}
	var encodings []Encoding
	if mediaStream {
		encodings = append(encodings, EncodingMediaStream)
	}
	encodings = append(encodings, applePictureEncodings(quality)...)
	return append(encodings, appleMetadataEncodings...)
}

func (c *Client) armMessage(width, height int) []byte {
	if !c.info.Accepts(0x09) {
		return nil
	}
	c.access.Lock()
	pushing, interval := c.pushing && !c.downloading, c.updateInterval
	c.access.Unlock()
	microseconds := uint32(math.MaxUint32)
	if pushing {
		microseconds = uint32(min(max(interval, 0)/time.Microsecond, math.MaxUint32-1))
	}
	return autoFramebufferUpdateMessage(microseconds, width, height)
}

func (c *Client) SetUpdateInterval(interval time.Duration) error {
	if c.options.FileTransferOnly {
		return nil
	}
	c.access.Lock()
	rearm := interval != c.updateInterval && c.pushing && !c.downloading && !c.mediaStream
	c.updateInterval = interval
	c.access.Unlock()
	if !rearm {
		return nil
	}
	width, height := c.FramebufferSize()
	arm := c.armMessage(width, height)
	if arm == nil {
		return nil
	}
	return c.send(arm)
}

func (c *Client) watch(done <-chan struct{}) {
	if c.options.FileTransferOnly {
		return
	}
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-done:
			return
		case <-ticker.C:
		}
		pixels := c.pixelsReceived.Load()
		c.access.Lock()
		mediaStream := c.mediaStream
		video := c.media != nil && c.media.videoArrived.Load()
		quiet := mediaStream && (pixels || video)
		pushing := c.pushing && !c.downloading
		c.access.Unlock()
		c.keepAwake()
		if quiet {
			continue
		}
		width, height := c.FramebufferSize()
		idle := time.Since(time.Unix(0, c.lastUpdate.Load()))
		switch {
		case !pixels && mediaStream:
			c.send(framebufferUpdateRequestMessage(false, 1, 1))
		case !pixels:
			c.send(framebufferUpdateRequestMessage(false, width, height))
		case !pushing && idle > 3*time.Second:
			c.send(framebufferUpdateRequestMessage(true, width, height))
		}
	}
}

func (c *Client) Run() error {
	defer c.handler.StateChanged(StateClosed)
	c.running = true
	c.lastUpdate.Store(time.Now().UnixNano())
	done := make(chan struct{})
	defer close(done)
	if !c.options.FileTransferOnly {
		go c.watch(done)
	}
	var err error
	for err == nil {
		err = c.receiveMessage()
	}
	closing := c.closed.Load()
	if !closing {
		c.abort(err)
	}
	c.Close()
	closedAt := time.Now()
	c.mediaLifecycle.Lock()
	c.access.Lock()
	session := c.media
	c.media = nil
	c.access.Unlock()
	c.mediaLifecycle.Unlock()
	if session != nil {
		session.stream.Drain(closedAt)
		session.stream.Close()
		session.notifyStopped(nil)
	}
	c.access.Lock()
	fileCopy := c.fileCopy
	c.access.Unlock()
	if fileCopy != nil {
		fileCopy.Close(err)
	}
	if closing && E.IsClosed(err) {
		err = nil
	}
	writerFailed := c.writerError != nil && !errors.Is(c.writerError, net.ErrClosed)
	if writerFailed && (err == nil || errors.Is(err, net.ErrClosed)) {
		err = c.writerError
	}
	return err
}

const (
	fileCopyDrainTimeout = 2 * time.Second
	fileCopyStopTimeout  = time.Second
)

func (c *Client) Close() error {
	return c.CloseWith(nil)
}

func (c *Client) CloseWith(last []byte) error {
	c.closeOnce.Do(func() {
		c.finishPaste()
		fileCopy := c.FileCopy()
		// screensharingd's CloseThisConnection holds the viewer lock while FileCopy_StopAllSessions
		// waits for every file copy thread to exit, and those threads take the same lock to forward
		// each record up to End (104) or ReceiverDone (200), so a connection closed before then
		// wedges the daemon (screensharingd 756.36.5.2, macOS 27.0.1 26A434,
		// CloseThisConnection 0x100030a00, FileCopy_StopAllSessions 0x10005f820,
		// ServerFileSenderThread 0x100062bac, FileReceiveToolListenerThread 0x100064760).
		ctx, cancel := context.WithTimeout(c.ctx, fileCopyDrainTimeout)
		drained := fileCopy.Quiesce(ctx) == nil
		cancel()
		fileCopy.Close(net.ErrClosed)
		if !drained {
			ctx, cancel = context.WithTimeout(c.ctx, fileCopyStopTimeout)
			_ = fileCopy.Quiesce(ctx)
			cancel()
		}
		c.StopScrollMomentum()
		if !c.options.FileTransferOnly {
			if err := c.SetMediaStream(false); err != nil {
				c.logger.Debug("stop media stream while closing", "error", err)
			}
		}
		if last != nil {
			_ = c.send(last)
		}
		c.mediaLifecycle.Lock()
		c.closed.Store(true)
		c.mediaLifecycle.Unlock()
		clipboardSendDone := c.stopClipboardSender()
		c.stopClipboardReceiver()
		c.outbox.Close(net.ErrClosed)
		<-c.writerDone
		c.conn.Close()
		c.recordAppleSessionClose()
		c.cancel(nil)
		if clipboardSendDone != nil {
			<-clipboardSendDone
		}
	})
	return c.writerError
}

func (c *Client) Abort() error {
	c.abort(context.Canceled)
	return nil
}

func (c *Client) abort(err error) {
	c.closed.Store(true)
	c.abortScrollMomentum()
	c.stopClipboardSender()
	c.stopClipboardReceiver()
	c.cancel(err)
	c.outbox.Abort(err)
	c.conn.Close()
	c.recordAppleSessionClose()
}

func (c *Client) recordAppleSessionClose() {
	if c.info.Dialect != DialectApple {
		return
	}
	c.appleCloseOnce.Do(func() {
		recordAppleSessionClose(c.options.Address, time.Now())
	})
}

func (c *Client) send(message []byte) error {
	if enabled, ok := autoPasteboardMessageState(message); ok {
		return c.sendAutoPasteboard(enabled, false)
	}
	return c.outbox.Push(message, false)
}

func autoPasteboardMessageState(message []byte) (bool, bool) {
	if len(message) != 8 || message[0] != 0x15 || message[1] != 0 || message[2] != 0 ||
		message[4] != 0 || message[5] != 0 || message[6] != 0 || message[7] != 0 {
		return false, false
	}
	switch message[3] {
	case 1:
		return true, true
	case 2:
		return false, true
	default:
		return false, false
	}
}

func (c *Client) sendAutoPasteboard(enabled, force bool) error {
	c.access.Lock()
	defer c.access.Unlock()
	if enabled && !c.sharedClipboard {
		return nil
	}
	if !force && c.autoPasteboard.subscribed == enabled {
		return nil
	}
	err := c.outbox.Push(autoPasteboardMessage(enabled), false)
	if err == nil {
		c.autoPasteboard.subscribed = enabled
	}
	return err
}

func (c *Client) SendMessage(message []byte) error {
	return c.outbox.PushWait(message)
}

func (c *Client) resizeLocked(width, height int) (bool, error) {
	if width <= 0 || height <= 0 {
		return false, E.New("rfb: framebuffer size ", width, "x", height)
	}
	if c.framebuffer != nil && c.width == width && c.height == height {
		return false, nil
	}
	c.logger.Debug("framebuffer resize", "width", width, "height", height)
	c.width, c.height = width, height
	c.size.Store(uint64(width)<<32 | uint64(height))
	framebuffer, err := c.handler.ResizeFramebuffer(width, height)
	if err != nil {
		return false, err
	}
	if framebuffer == nil {
		framebuffer = bgra.New(width, height)
	}
	err = c.checkFramebuffer(framebuffer)
	if err != nil {
		return false, err
	}
	c.framebuffer = framebuffer
	c.decoders.resetMVS(width, height)
	return true, nil
}

func (c *Client) checkFramebuffer(framebuffer *bgra.Image) error {
	err := framebuffer.Validate()
	if err != nil {
		return err
	}
	if framebuffer.Width != c.width || framebuffer.Height != c.height {
		return E.New("rfb: framebuffer is ", framebuffer.Width, "x", framebuffer.Height, ", the session is ", c.width, "x", c.height)
	}
	return nil
}

func (c *Client) SetFramebuffer(framebuffer *bgra.Image) error {
	if c.options.FileTransferOnly {
		return nil
	}
	c.framebufferAccess.Lock()
	err := c.checkFramebuffer(framebuffer)
	if err == nil {
		c.framebuffer = framebuffer
	}
	c.framebufferAccess.Unlock()
	if err != nil {
		return err
	}
	return c.RequestRefresh()
}

func (c *Client) FramebufferSize() (int, int) {
	size := c.size.Load()
	return int(size >> 32), int(uint32(size))
}

func (c *Client) receiveMessage() error {
	messageType, err := c.stream.u8()
	if err != nil {
		return err
	}
	switch messageType {
	case 0:
		return c.receiveFramebufferUpdate()
	case 1:
		header, err := c.stream.bytes(5)
		if err != nil {
			return err
		}
		count := binary.BigEndian.Uint16(header[3:])
		return c.stream.discard(int(count) * 6)
	case 2:
		c.handler.Bell()
		return nil
	case 3:
		return c.receiveCutText()
	case 0x14:
		err := c.receiveStatus()
		if err != nil {
			return err
		}
		if c.running {
			return c.releaseInput()
		}
		return nil
	case 0x15:
		return c.receiveAccessibility()
	case 0x1e:
		return c.receiveDropDestination()
	case 0x1f:
		return c.receivePasteboard()
	case 0x20:
		return c.receiveDrag()
	case filecopy.MessageType:
		c.access.Lock()
		fileCopy := c.fileCopy
		c.access.Unlock()
		if fileCopy != nil {
			return fileCopy.ReadMessage(c.stream)
		}
	}
	return E.New("rfb: unknown server message type 0x", strconv.FormatUint(uint64(messageType), 16))
}

func (c *Client) receiveFramebufferUpdate() error {
	_, err := c.stream.u8()
	if err != nil {
		return err
	}
	count, err := c.stream.u16()
	if err != nil {
		return err
	}
	c.framebufferAccess.Lock()
	update, err := c.receiveRectangles(int(count))
	c.framebufferAccess.Unlock()
	if err != nil {
		return err
	}
	c.lastUpdate.Store(time.Now().UnixNano())
	if !update.Dirty.Empty() {
		if !c.pixelsReceived.Swap(true) {
			err = c.releaseInput()
			if err != nil {
				return err
			}
			c.access.Lock()
			if !c.holdsDisplayChangesLocked() && len(c.heldDisplay) > 0 {
				err = c.releaseDisplayChangesLocked()
			}
			c.access.Unlock()
			if err != nil {
				return err
			}
		}
		c.handler.FramebufferUpdated(update)
	}
	return c.afterUpdate()
}

func (c *Client) afterUpdate() error {
	if c.options.FileTransferOnly || !c.running || c.closed.Load() {
		return nil
	}
	c.access.Lock()
	pushing, mediaStream := c.pushing && !c.downloading, c.mediaStream
	c.access.Unlock()
	if pushing || mediaStream {
		return nil
	}
	return c.send(framebufferUpdateRequestMessage(true, c.width, c.height))
}

func (c *Client) receiveRectangles(count int) (Update, error) {
	var update Update
	c.dirty.Reset()
	for i := 0; i < count; i++ {
		header := c.stream.scratch[:12]
		err := c.stream.readFull(header)
		if err != nil {
			return update, err
		}
		rectangle := Rectangle{
			X:        int(binary.BigEndian.Uint16(header[0:])),
			Y:        int(binary.BigEndian.Uint16(header[2:])),
			Width:    int(binary.BigEndian.Uint16(header[4:])),
			Height:   int(binary.BigEndian.Uint16(header[6:])),
			Encoding: Encoding(int32(binary.BigEndian.Uint32(header[8:]))),
		}
		if rectangle.Encoding == EncodingLastRect {
			break
		}
		prevFramebuffer := c.framebuffer
		err = c.receiveRectangle(rectangle)
		if err != nil {
			return update, E.Cause(err, "read ", rectangle.Encoding, " rectangle ", rectangle)
		}
		if c.framebuffer != prevFramebuffer {
			// A DesktopSize / ExtendedDesktopSize / DisplayInfo rectangle replaced the
			// framebuffer mid-update; drop pre-resize dirty coordinates so they cannot be
			// applied against the new dimensions.
			update = Update{}
			c.dirty.Reset()
		}
		if rectangle.Encoding.carriesPixels() && !rectangle.Empty() {
			bounds := image.Rect(rectangle.X, rectangle.Y, rectangle.X+rectangle.Width, rectangle.Y+rectangle.Height).Intersect(c.framebuffer.Bounds())
			if !bounds.Empty() {
				clipped := Rectangle{X: bounds.Min.X, Y: bounds.Min.Y, Width: bounds.Dx(), Height: bounds.Dy(), Encoding: rectangle.Encoding}
				update.Dirty = update.Dirty.Union(clipped)
				c.dirty.Add(bounds)
				if clipped.Width*clipped.Height > update.Largest.Width*update.Largest.Height {
					update.Largest = clipped
				}
			}
		}
	}
	update.DirtyRects = c.dirty.Finish()
	return update, nil
}

func (c *Client) receiveRectangle(rectangle Rectangle) error {
	switch rectangle.Encoding {
	case EncodingRaw, EncodingCopyRect, EncodingHextile, EncodingZlib, EncodingZRLE,
		EncodingAppleHalftone, EncodingAppleGray, EncodingAppleThousands, EncodingMVS:
		return c.decoders.decode(c.stream, c.framebuffer, rectangle)
	case EncodingDesktopSize:
		return c.resizeAndRefresh(rectangle.Width, rectangle.Height)
	case EncodingExtendedDesktopSize:
		return c.receiveExtendedDesktopSize(rectangle)
	case EncodingDesktopName:
		length, err := c.stream.u32()
		if err != nil {
			return err
		}
		kept := min(length, 1<<16)
		name, err := c.stream.bytes(int(kept))
		if err != nil {
			return err
		}
		err = c.stream.discard(int(length - kept))
		if err != nil {
			return err
		}
		c.info.Name = decodeName(name)
		return nil
	case EncodingRichCursor:
		return c.receiveRichCursor(rectangle)
	case EncodingPointerPosition, EncodingCursorPosition:
		c.handler.CursorMoved(rectangle.X, rectangle.Y)
		return nil
	case EncodingCursorImage:
		return c.receiveCursorImage(rectangle)
	case EncodingRekey:
		return c.receiveRekey()
	case EncodingDisplayLayout:
		err := c.receiveDisplayLayout()
		if err != nil {
			return err
		}
		if c.running {
			return c.releaseInput()
		}
		return nil
	case EncodingDisplayInfo:
		return c.receiveDisplayInfo(rectangle)
	case EncodingKeyboardSource:
		return c.receiveKeyboardSource()
	case EncodingDeviceInfo:
		return c.receiveDeviceInfo()
	case EncodingVendorKeysyms:
		return c.receiveVendorKeysyms()
	case EncodingUserInfo:
		length, err := c.stream.u16()
		if err != nil {
			return err
		}
		return c.stream.discard(int(length))
	case EncodingMediaStream:
		return c.receiveMediaStream()
	default:
		return E.New("rfb: unsupported encoding")
	}
}

func (c *Client) receiveRekey() error {
	body, err := c.stream.bytes(rekeySize)
	if err != nil {
		return err
	}
	_, wrapKey := c.wrapCipher()
	generation, keys, err := unwrapRekey(wrapKey, body)
	if err != nil {
		return err
	}
	c.recordEncoderMu.Lock()
	c.access.Lock()
	wasPending := c.pendingRekey
	prevSource := c.stream.source
	var prevDecoder recordDecoder
	hadRecordReader := false
	if r, ok := prevSource.(*recordReader); ok {
		prevDecoder = r.decoder
		hadRecordReader = true
	}
	err = c.stream.startRecords(keys)
	if err != nil {
		c.access.Unlock()
		c.recordEncoderMu.Unlock()
		return err
	}
	if !wasPending && c.recordEncoder != nil {
		err = c.recordEncoder.rekey(keys)
		if err != nil {
			if hadRecordReader {
				prevSource.(*recordReader).decoder = prevDecoder
			} else {
				c.stream.source = prevSource
			}
			c.access.Unlock()
			c.recordEncoderMu.Unlock()
			return err
		}
	}
	c.setWrapKeyLocked(keys.key[:])
	c.rekeyKeys = keys
	c.pendingRekey = false
	c.access.Unlock()
	c.recordEncoderMu.Unlock()
	c.logger.Debug("rekey", "generation", generation, "pending", wasPending)
	return nil
}

func (c *Client) resizeAndRefresh(width, height int) error {
	if c.options.FileTransferOnly {
		return nil
	}
	changed, err := c.resizeLocked(width, height)
	if err != nil || !changed || !c.running {
		return err
	}
	return c.send(framebufferUpdateRequestMessage(false, c.width, c.height))
}

func (c *Client) receiveExtendedDesktopSize(rectangle Rectangle) error {
	count, err := c.stream.u8()
	if err != nil {
		return err
	}
	err = c.stream.discard(3 + int(count)*16)
	if err != nil {
		return err
	}
	if rectangle.Y != 0 {
		c.logger.Debug("desktop size change refused", "reason", rectangle.X, "status", rectangle.Y)
		return nil
	}
	return c.resizeAndRefresh(rectangle.Width, rectangle.Height)
}

func (c *Client) RequestRefresh() error {
	if c.options.FileTransferOnly {
		return nil
	}
	width, height := c.FramebufferSize()
	return c.send(framebufferUpdateRequestMessage(false, width, height))
}

func (c *Client) SetQuality(quality Quality) error {
	c.access.Lock()
	c.quality = quality
	preparing := c.preparing
	c.access.Unlock()
	if preparing {
		return nil
	}
	err := c.send(setEncodingsMessage(c.encodings()))
	if err != nil {
		return err
	}
	return c.RequestRefresh()
}

func (c *Client) SetMediaStream(enabled bool) error {
	if c.options.FileTransferOnly {
		return nil
	}
	c.access.Lock()
	c.mediaStream = enabled
	preparing := c.preparing
	var releaseErr error
	if !enabled && !c.holdsDisplayChangesLocked() && len(c.heldDisplay) > 0 {
		releaseErr = c.releaseDisplayChangesLocked()
	}
	c.access.Unlock()
	if preparing {
		return nil
	}
	err := c.send(setEncodingsMessage(c.encodings()))
	if err != nil {
		return err
	}
	width, height := c.FramebufferSize()
	if err := c.rearm(width, height); err != nil {
		return err
	}
	return releaseErr
}

func (c *Client) resetObserveInputLocked() *scrollMomentum {
	clear(c.touch.contacts[:])
	c.gestures.active = 0
	c.gestures.scrollRemainderX = 0
	c.gestures.scrollRemainderY = 0
	momentum := c.gestures.momentum
	c.gestures.momentum = nil
	if momentum != nil {
		momentum.ended = true
	}
	return momentum
}

func (c *Client) SetMode(mode Mode) error {
	c.access.Lock()
	c.mode = mode
	var momentum *scrollMomentum
	if mode == ModeObserve {
		momentum = c.resetObserveInputLocked()
	}
	c.access.Unlock()
	if momentum != nil {
		close(momentum.stop)
	}
	if c.info.Dialect != DialectApple {
		return nil
	}
	return c.send(setModeMessage(mode))
}

func (c *Client) Mode() Mode {
	c.access.Lock()
	defer c.access.Unlock()
	return c.mode
}

func (c *Client) SelectDisplay(id uint32) error {
	c.access.Lock()
	defer c.access.Unlock()
	return c.sendDisplayChangeLocked(setDisplayMessage(id), true)
}

func (c *Client) rearm(width, height int) error {
	if c.options.FileTransferOnly {
		return nil
	}
	for _, message := range c.updateRequests(width, height) {
		err := c.send(message)
		if err != nil {
			return err
		}
	}
	return nil
}

func (c *Client) setWrapKey(key []byte) {
	c.access.Lock()
	c.setWrapKeyLocked(key)
	c.access.Unlock()
}

func (c *Client) setWrapKeyLocked(key []byte) {
	copy(c.wrapKey[:], key)
	if len(key) >= len(c.wrapKey) {
		c.wrapBlock, _ = aes.NewCipher(c.wrapKey[:])
	} else {
		c.wrapBlock = nil
	}
}

func (c *Client) wrapCipher() (cipher.Block, [16]byte) {
	c.access.Lock()
	defer c.access.Unlock()
	return c.wrapBlock, c.wrapKey
}

func (c *Client) encodeRecord(wire []byte, messages [][]byte) []byte {
	c.recordEncoderMu.Lock()
	defer c.recordEncoderMu.Unlock()
	return c.recordEncoder.encode(wire, messages)
}

func (c *Client) updateRequests(width, height int) [][]byte {
	if c.options.FileTransferOnly {
		return nil
	}
	c.access.Lock()
	mediaStream := c.mediaStream
	c.access.Unlock()
	if mediaStream {
		messages := [][]byte{framebufferUpdateRequestMessage(false, 1, 1)}
		if c.info.Accepts(0x09) {
			// Interval 0 delivers 0x450 cursor shape updates immediately without
			// 1-1.8s AutoFrameBufferUpdate pacing while EncodingMediaStream + 1x1
			// still suppress full-screen TCP pixels.
			messages = append(messages, autoFramebufferUpdateMessage(0, 1, 1))
		}
		return messages
	}
	messages := [][]byte{framebufferUpdateRequestMessage(false, width, height)}
	if arm := c.armMessage(width, height); arm != nil {
		messages = append(messages, arm)
	}
	return messages
}
