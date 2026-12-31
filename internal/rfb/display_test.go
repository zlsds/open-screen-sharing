package rfb

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"math"
	"net"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
)

type displayWireConn struct {
	writes chan []byte
}

func (c *displayWireConn) Read([]byte) (int, error) {
	return 0, io.EOF
}

func (c *displayWireConn) Write(data []byte) (int, error) {
	c.writes <- append([]byte(nil), data...)
	return len(data), nil
}

func (c *displayWireConn) Close() error {
	return nil
}

func (c *displayWireConn) LocalAddr() net.Addr {
	return nil
}

func (c *displayWireConn) RemoteAddr() net.Addr {
	return nil
}

func (c *displayWireConn) SetDeadline(time.Time) error {
	return nil
}

func (c *displayWireConn) SetReadDeadline(time.Time) error {
	return nil
}

func (c *displayWireConn) SetWriteDeadline(time.Time) error {
	return nil
}

func newDisplayTestClient(t *testing.T, sharedClipboard bool) (*Client, *displayWireConn) {
	t.Helper()
	conn := &displayWireConn{writes: make(chan []byte, 128)}
	box := outbox.New()
	writer := outbox.NewWriter(conn)
	ctx, cancel := context.WithCancelCause(context.Background())
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()
	client := &Client{
		logger:          slog.New(slog.DiscardHandler),
		handler:         &pasteTestHandler{},
		options:         Options{Clipboard: sharedClipboard, FileTransferOnly: true},
		info:            ServerInfo{Dialect: DialectApple},
		conn:            conn,
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		running:         true,
		scale:           1,
		sharedClipboard: sharedClipboard,
	}
	t.Cleanup(func() {
		cancel(io.EOF)
		box.Abort(io.EOF)
		_ = conn.Close()
		<-writerDone
	})
	return client, conn
}

func sendAutoPasteboardPrelude(t *testing.T, client *Client) {
	t.Helper()
	if err := client.outbox.Push(autoPasteboardMessage(true), false); err != nil {
		t.Fatalf("queue autoPasteboard prelude: %v", err)
	}
	client.access.Lock()
	client.autoPasteboard.subscribed = true
	client.access.Unlock()
}

func waitKeyboardQueue(t *testing.T, client *Client) {
	t.Helper()
	done := make(chan struct{})
	client.enqueueKeyboard(func() {
		close(done)
	})
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for keyboard queue")
	}
}

func displayLayoutFrame(sessionState uint32, width, height uint16, virtualDisplay bool) []byte {
	count := 1
	if virtualDisplay {
		count = 2
	}
	payload := make([]byte, layoutHeaderSize+count*layoutRecordSize)
	binary.BigEndian.PutUint16(payload[0:], 3)
	binary.BigEndian.PutUint16(payload[2:], width)
	binary.BigEndian.PutUint16(payload[4:], height)
	binary.BigEndian.PutUint16(payload[6:], width)
	binary.BigEndian.PutUint16(payload[8:], height)
	binary.BigEndian.PutUint32(payload[0x0a:], 1)
	binary.BigEndian.PutUint32(payload[0x0e:], sessionState)
	binary.BigEndian.PutUint16(payload[0x12:], uint16(count))
	writeRecord := func(index int, id, flags uint32) {
		record := payload[layoutHeaderSize+index*layoutRecordSize:]
		binary.BigEndian.PutUint64(record[0x00:], math.Float64bits(2))
		binary.BigEndian.PutUint64(record[0x08:], math.Float64bits(1))
		binary.BigEndian.PutUint32(record[0x10:], id)
		binary.BigEndian.PutUint16(record[0x14:], 0)
		binary.BigEndian.PutUint16(record[0x16:], 0)
		binary.BigEndian.PutUint16(record[0x18:], height)
		binary.BigEndian.PutUint16(record[0x1a:], width)
		binary.BigEndian.PutUint16(record[0x1c:], 0)
		binary.BigEndian.PutUint16(record[0x1e:], 0)
		binary.BigEndian.PutUint16(record[0x20:], height)
		binary.BigEndian.PutUint16(record[0x22:], width)
		binary.BigEndian.PutUint32(record[0x24:], flags)
	}
	writeRecord(0, 1, DisplayFlagMain)
	if virtualDisplay {
		writeRecord(1, 2, DisplayFlagVirtual)
	}
	frame := binary.BigEndian.AppendUint16(nil, uint16(len(payload)))
	return append(frame, payload...)
}

func flushDisplayTestWrites(t *testing.T, client *Client, conn *displayWireConn) []byte {
	t.Helper()
	if err := client.SendMessage([]byte{0x99, 0, 0, 0, 0, 0, 0, 0}); err != nil {
		t.Fatalf("flush writes: %v", err)
	}
	var wire []byte
	for {
		select {
		case chunk := <-conn.writes:
			wire = append(wire, chunk...)
		default:
			return wire
		}
	}
}

func splitDisplayTestMessages(t *testing.T, wire []byte) [][]byte {
	t.Helper()
	if len(wire)%8 != 0 {
		t.Fatalf("wire length %d is not a multiple of 8: %x", len(wire), wire)
	}
	messages := make([][]byte, 0, len(wire)/8)
	for len(wire) > 0 {
		messages = append(messages, wire[:8])
		wire = wire[8:]
	}
	return messages
}

func countAutoPasteboard(messages [][]byte, enabled bool) int {
	want := autoPasteboardMessage(enabled)
	count := 0
	for _, message := range messages {
		if bytes.Equal(message, want) {
			count++
		}
	}
	return count
}

func TestDisplayLayoutResizeDoesNotRepeatAutoPasteboard(t *testing.T) {
	client, conn := newDisplayTestClient(t, true)
	sendAutoPasteboardPrelude(t, client)
	frames := append(displayLayoutFrame(0x4, 800, 600, false), displayLayoutFrame(0x5, 1600, 1200, true)...)
	reader := bufio.NewReader(bytes.NewReader(frames))
	client.stream = &stream{raw: reader, source: reader}
	if err := client.receiveDisplayLayout(); err != nil {
		t.Fatalf("initial display layout: %v", err)
	}
	if err := client.receiveDisplayLayout(); err != nil {
		t.Fatalf("virtual display layout: %v", err)
	}
	messages := splitDisplayTestMessages(t, flushDisplayTestWrites(t, client, conn))
	if got := countAutoPasteboard(messages, true); got != 1 {
		t.Fatalf("autoPasteboard(true) messages = %d, want 1 (prelude only)", got)
	}
}

func TestDisplayLayoutResendsAutoPasteboardOnConsoleStateTransition(t *testing.T) {
	client, conn := newDisplayTestClient(t, true)
	sendAutoPasteboardPrelude(t, client)
	frames := append(displayLayoutFrame(0x4, 800, 600, false), displayLayoutFrame(0x1c, 800, 600, false)...)
	frames = append(frames, displayLayoutFrame(0x1c, 800, 600, false)...)
	reader := bufio.NewReader(bytes.NewReader(frames))
	client.stream = &stream{raw: reader, source: reader}
	for index := range 3 {
		if err := client.receiveDisplayLayout(); err != nil {
			t.Fatalf("display layout %d: %v", index, err)
		}
	}
	messages := splitDisplayTestMessages(t, flushDisplayTestWrites(t, client, conn))
	if got := countAutoPasteboard(messages, true); got != 2 {
		t.Fatalf("autoPasteboard(true) messages = %d, want 2 (prelude and lock transition)", got)
	}
}

func TestSetSharedClipboardToggleReenablesAutoPasteboard(t *testing.T) {
	client, conn := newDisplayTestClient(t, true)
	sendAutoPasteboardPrelude(t, client)
	if err := client.SetSharedClipboard(false); err != nil {
		t.Fatalf("SetSharedClipboard(false): %v", err)
	}
	waitKeyboardQueue(t, client)
	client.access.Lock()
	subscribedAfterDisable := client.autoPasteboard.subscribed
	client.access.Unlock()
	if subscribedAfterDisable {
		t.Fatal("autoPasteboard still marked subscribed after disabling clipboard sharing")
	}
	if err := client.SetSharedClipboard(true); err != nil {
		t.Fatalf("SetSharedClipboard(true): %v", err)
	}
	waitKeyboardQueue(t, client)
	client.access.Lock()
	subscribedAfterEnable := client.autoPasteboard.subscribed
	client.access.Unlock()
	if !subscribedAfterEnable {
		t.Fatal("autoPasteboard not marked subscribed after enabling clipboard sharing")
	}
	messages := splitDisplayTestMessages(t, flushDisplayTestWrites(t, client, conn))
	var autoPasteboardMessages [][]byte
	clipboardRequests := 0
	for _, message := range messages {
		if len(message) == 8 && message[0] == 0x15 {
			autoPasteboardMessages = append(autoPasteboardMessages, message)
		}
		if len(message) == 8 && message[0] == 0x0b {
			clipboardRequests++
		}
	}
	wantAutoPasteboard := [][]byte{
		autoPasteboardMessage(true),
		autoPasteboardMessage(false),
		autoPasteboardMessage(true),
	}
	if len(autoPasteboardMessages) != len(wantAutoPasteboard) {
		t.Fatalf("autoPasteboard messages = %x, want %x", autoPasteboardMessages, wantAutoPasteboard)
	}
	for index := range wantAutoPasteboard {
		if !bytes.Equal(autoPasteboardMessages[index], wantAutoPasteboard[index]) {
			t.Fatalf("autoPasteboard message %d = %x, want %x", index, autoPasteboardMessages[index], wantAutoPasteboard[index])
		}
	}
	if clipboardRequests != 1 {
		t.Fatalf("RequestClipboard messages = %d, want 1", clipboardRequests)
	}
}
