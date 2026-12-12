package rfb

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"net"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
)

type pasteTestHandler struct {
	clipboard chan *Clipboard
	statuses  chan Status
}

func (h *pasteTestHandler) StateChanged(State)                              {}
func (h *pasteTestHandler) ResizeFramebuffer(int, int) (*bgra.Image, error) { return nil, nil }
func (h *pasteTestHandler) FramebufferUpdated(Update)                       {}
func (h *pasteTestHandler) CursorChanged(*Cursor)                           {}
func (h *pasteTestHandler) CursorMoved(int, int)                            {}
func (h *pasteTestHandler) DisplaysChanged(*DisplayLayout)                  {}
func (h *pasteTestHandler) ClipboardReceived(cb *Clipboard) {
	if h.clipboard != nil {
		h.clipboard <- cb
	}
}
func (h *pasteTestHandler) ClipboardFailed(ClipboardProblem, error)        {}
func (h *pasteTestHandler) Bell()                                          {}
func (h *pasteTestHandler) KeyboardSourceChanged(KeyboardSource)           {}
func (h *pasteTestHandler) StatusReceived(s Status) {
	if h.statuses != nil {
		h.statuses <- s
	}
}
func (h *pasteTestHandler) DeviceInfoReceived(DeviceInfo)                  {}
func (h *pasteTestHandler) RemoteDragChanged(*RemoteDrag)                  {}
func (h *pasteTestHandler) DropDestinationReceived(uint32, string)         {}
func (h *pasteTestHandler) SystemCommandsChanged([]SystemCommand)          {}
func (h *pasteTestHandler) Accessibility(uint32, uint32, uint32, []byte)   {}
func (h *pasteTestHandler) ChooseSession(SessionRequest) (SessionChoice, error) {
	var choice SessionChoice
	return choice, nil
}

type readerConn struct {
	net.Conn
	*bytes.Reader
}

func (c readerConn) Read(p []byte) (int, error) {
	return c.Reader.Read(p)
}

func newTestPasteClient(t *testing.T, cached *Clipboard) (*Client, <-chan *Clipboard) {
	t.Helper()
	client, sent, _, _ := newTestPasteClientFull(t, cached)
	return client, sent
}

func newTestPasteClientFull(t *testing.T, cached *Clipboard) (*Client, <-chan *Clipboard, <-chan struct{}, *pasteTestHandler) {
	t.Helper()
	clientConn, serverConn := net.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	sentPasteboards := make(chan *Clipboard, 16)
	clipboardRequests := make(chan struct{}, 16)
	go func() {
		defer serverConn.Close()
		s := newStream(serverConn)
		for {
			msgType, err := s.u8()
			if err != nil {
				return
			}
			switch msgType {
			case 0x04: // KeyEvent (1 + 7 bytes)
				if err := s.discard(7); err != nil {
					return
				}
			case 0x0b: // RequestClipboard (1 + 7 bytes)
				if err := s.discard(7); err != nil {
					return
				}
				clipboardRequests <- struct{}{}
			case 0x1f: // Pasteboard
				header, err := s.bytes(15)
				if err != nil {
					return
				}
				uncompressed := binary.BigEndian.Uint32(header[7:11])
				compressedSize := binary.BigEndian.Uint32(header[11:15])
				compressed, err := s.bytes(int(compressedSize))
				if err != nil {
					return
				}
				archive, err := inflatePasteboard(compressed, uncompressed)
				if err != nil {
					return
				}
				cb, err := parsePasteboardArchive(archive)
				if err != nil {
					return
				}
				sentPasteboards <- cb
			default:
				return
			}
		}
	}()

	handler := &pasteTestHandler{
		clipboard: make(chan *Clipboard, 16),
		statuses:  make(chan Status, 16),
	}
	client := &Client{
		handler:         handler,
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		mode:            ModeControl,
		running:         true,
		pushing:         true,
		sharedClipboard: true,
		inputReady:      true,
		heldKeys:        make(map[uint32]bool),
	}
	client.keyboard.pasteboard = cached

	t.Cleanup(func() {
		cancel(io.EOF)
		box.Abort(io.EOF)
		_ = clientConn.Close()
		_ = serverConn.Close()
		<-writerDone
	})
	return client, sentPasteboards, clipboardRequests, handler
}

func TestPasteFetchTimeoutReduced(t *testing.T) {
	if pasteFetchTimeout != 150*time.Millisecond {
		t.Fatalf("expected pasteFetchTimeout = 150ms, got %v", pasteFetchTimeout)
	}
}

func TestPasteTextRestoresWhenMacClipboardUnchanged(t *testing.T) {
	origDelay := pasteRestoreDelay
	pasteRestoreDelay = 80 * time.Millisecond
	t.Cleanup(func() { pasteRestoreDelay = origDelay })

	client, sent := newTestPasteClient(t, NewTextClipboard("original-mac-clipboard"))

	if err := client.PasteText("你好😀"); err != nil {
		t.Fatalf("PasteText failed: %v", err)
	}

	// First pasteboard message must be the transient pasted text.
	select {
	case cb := <-sent:
		text, ok := cb.Text()
		if !ok || text != "你好😀" {
			t.Fatalf("expected temporary paste text '你好😀', got %q (ok=%v)", text, ok)
		}
		if !isTransientPasteboard(cb) {
			t.Fatal("expected temporary pasteboard to carry TransientType flavor")
		}
		// Simulate an unexpected echo of our own transient pasteboard: must NOT cancel restore!
		client.pasteboardReceived(cb)
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for temporary pasteboard message")
	}

	// After pasteRestoreDelay, the original clipboard MUST be restored.
	select {
	case restored := <-sent:
		text, ok := restored.Text()
		if !ok || text != "original-mac-clipboard" {
			t.Fatalf("expected restored clipboard 'original-mac-clipboard', got %q (ok=%v)", text, ok)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for delayed clipboard restore")
	}
}

func TestPasteTextCancelsRestoreOnNewMacCopy(t *testing.T) {
	origDelay := pasteRestoreDelay
	pasteRestoreDelay = 120 * time.Millisecond
	t.Cleanup(func() { pasteRestoreDelay = origDelay })

	client, sent := newTestPasteClient(t, NewTextClipboard("original-mac-clipboard"))

	if err := client.PasteText("中文测试"); err != nil {
		t.Fatalf("PasteText failed: %v", err)
	}

	// Wait for the temporary paste to be sent.
	select {
	case cb := <-sent:
		if text, _ := cb.Text(); text != "中文测试" {
			t.Fatalf("expected temporary paste '中文测试', got %q", text)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for temporary paste")
	}

	// User presses Cmd+C on the Mac within the restore window -> Mac sends new non-transient pasteboard.
	client.pasteboardReceived(NewTextClipboard("user-new-cmd-c"))

	// Verify paste state was cleared immediately and cache updated.
	client.access.Lock()
	activePaste := client.keyboard.paste
	cached := client.keyboard.pasteboard
	client.access.Unlock()
	if activePaste != nil {
		t.Fatal("expected pending paste restore to be canceled after new Mac copy")
	}
	if text, _ := cached.Text(); text != "user-new-cmd-c" {
		t.Fatalf("expected cached pasteboard to be 'user-new-cmd-c', got %q", text)
	}

	// Wait well past pasteRestoreDelay and verify NO restore overwrites the user's new Mac clipboard!
	select {
	case unexpected := <-sent:
		text, _ := unexpected.Text()
		t.Fatalf("delayed restore clobbered user's new Mac clipboard with %q", text)
	case <-time.After(250 * time.Millisecond):
	}
}

func TestPasteTextStatusRequestsClipboardAndFiltersTransientEcho(t *testing.T) {
	origDelay := pasteRestoreDelay
	pasteRestoreDelay = 200 * time.Millisecond
	t.Cleanup(func() { pasteRestoreDelay = origDelay })

	client, sent, requests, handler := newTestPasteClientFull(t, NewTextClipboard("original-mac-clipboard"))

	if err := client.PasteText("你好世界"); err != nil {
		t.Fatalf("PasteText failed: %v", err)
	}

	var transientCB *Clipboard
	select {
	case transientCB = <-sent:
		if !isTransientPasteboard(transientCB) {
			t.Fatal("expected temporary pasteboard to carry TransientType flavor")
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for temporary pasteboard")
	}

	// pasteText must NOT enqueue an ownPasteboardEchoes token.
	client.access.Lock()
	echoCount := len(client.keyboard.ownPasteboardEchoes)
	client.access.Unlock()
	if echoCount != 0 {
		t.Fatalf("expected 0 ownPasteboardEchoes from PasteText, got %d", echoCount)
	}

	// Even if an earlier SetClipboard left an ownPasteboardEchoes entry, StatusPasteboardChanged
	// during an active paste MUST still request the Mac clipboard so Cmd+C is never swallowed.
	client.expectOwnPasteboardEcho()
	statusPayload := []byte{
		0x00,       // padding
		0x00, 0x04, // length = 4
		0x00, 0x00, // reserved
		byte(StatusPasteboardChanged >> 8), byte(StatusPasteboardChanged),
	}
	client.stream = newStream(readerConn{Reader: bytes.NewReader(statusPayload)})
	if err := client.receiveStatus(); err != nil {
		t.Fatalf("receiveStatus failed: %v", err)
	}
	select {
	case <-requests:
	case <-time.After(time.Second):
		t.Fatal("expected RequestClipboard to be sent on StatusPasteboardChanged during active paste")
	}

	// Receiving a transient pasteboard echo must NOT fire handler.ClipboardReceived
	// and must NOT cancel the pending restore.
	transientWire, err := pasteboardMessage(transientCB, 0)
	if err != nil {
		t.Fatalf("pasteboardMessage(transient) failed: %v", err)
	}
	client.stream = newStream(readerConn{Reader: bytes.NewReader(transientWire[1:])})
	if err := client.receivePasteboard(); err != nil {
		t.Fatalf("receivePasteboard(transient) failed: %v", err)
	}
	select {
	case leaked := <-handler.clipboard:
		text, _ := leaked.Text()
		t.Fatalf("transient pasteboard leaked to ClipboardReceived: %q", text)
	default:
	}
	client.access.Lock()
	stillPending := client.keyboard.paste != nil
	client.access.Unlock()
	if !stillPending {
		t.Fatal("expected pending paste restore to stay active after transient echo")
	}

	// Receiving a real user Cmd+C pasteboard MUST fire handler.ClipboardReceived
	// and cancel the delayed restore.
	userCopyWire, err := pasteboardMessage(NewTextClipboard("user-cmd-c"), 0)
	if err != nil {
		t.Fatalf("pasteboardMessage(userCopy) failed: %v", err)
	}
	client.stream = newStream(readerConn{Reader: bytes.NewReader(userCopyWire[1:])})
	if err := client.receivePasteboard(); err != nil {
		t.Fatalf("receivePasteboard(userCopy) failed: %v", err)
	}
	select {
	case got := <-handler.clipboard:
		if text, _ := got.Text(); text != "user-cmd-c" {
			t.Fatalf("expected ClipboardReceived 'user-cmd-c', got %q", text)
		}
	case <-time.After(time.Second):
		t.Fatal("expected non-transient pasteboard to fire ClipboardReceived")
	}
	select {
	case unexpected := <-sent:
		text, _ := unexpected.Text()
		t.Fatalf("delayed restore clobbered user copy with %q", text)
	case <-time.After(300 * time.Millisecond):
	}
}

func TestPasteTextSendErrorDoesNotArmRestore(t *testing.T) {
	origDelay := pasteRestoreDelay
	pasteRestoreDelay = 50 * time.Millisecond
	t.Cleanup(func() { pasteRestoreDelay = origDelay })

	client, _ := newTestPasteClient(t, NewTextClipboard("original"))
	client.outbox.Abort(io.ErrClosedPipe)

	msg, err := pasteboardMessage(NewTextClipboard("x"), 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := client.pasteText(msg); err == nil {
		t.Fatal("expected pasteText to return send error on aborted outbox")
	}
	client.access.Lock()
	active := client.keyboard.paste
	client.access.Unlock()
	if active != nil {
		t.Fatal("expected c.keyboard.paste to remain nil when sendInput fails")
	}
}

func TestPasteTextSkipsSaveAndRestoreAbove256KiB(t *testing.T) {
	origDelay := pasteRestoreDelay
	pasteRestoreDelay = 60 * time.Millisecond
	t.Cleanup(func() { pasteRestoreDelay = origDelay })

	largePayload := bytes.Repeat([]byte("A"), maxRestorePasteboardBytes+4096)
	largeClipboard := &Clipboard{
		Items: []ClipboardItem{{
			Flavors: []ClipboardFlavor{{Type: "public.png", Data: largePayload}},
		}},
	}
	client, sent, requests, _ := newTestPasteClientFull(t, largeClipboard)

	// pasteboardToRestore must immediately return (nil, nil) without calling RequestClipboard.
	saved, err := client.pasteboardToRestore()
	if err != nil || saved != nil {
		t.Fatalf("pasteboardToRestore(large) = (%v, %v), want (nil, nil)", saved, err)
	}
	select {
	case <-requests:
		t.Fatal("pasteboardToRestore unexpectedly issued RequestClipboard for large cached clipboard")
	default:
	}

	// PasteText must send the transient paste and NOT re-upload the >256 KiB clipboard after pasteRestoreDelay.
	if err := client.PasteText("你好"); err != nil {
		t.Fatalf("PasteText failed: %v", err)
	}
	select {
	case cb := <-sent:
		if text, _ := cb.Text(); text != "你好" {
			t.Fatalf("expected transient paste '你好', got %q", text)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for transient paste")
	}

	// Even if restorePasteboard is directly called with a >256 KiB saved clipboard, it must skip upload.
	run := &textPaste{saved: largeClipboard, due: time.Now().Add(-time.Second)}
	client.access.Lock()
	client.keyboard.paste = run
	client.access.Unlock()
	client.restorePasteboard(run)

	select {
	case unexpected := <-sent:
		t.Fatalf("expected large clipboard restore to be skipped, but got %+v", unexpected)
	case <-time.After(150 * time.Millisecond):
	}
}
