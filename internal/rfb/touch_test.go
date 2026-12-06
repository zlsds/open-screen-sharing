package rfb

import (
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"net"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
)

type writeRecordConn struct {
	net.Conn
	writes chan []byte
}

func (c *writeRecordConn) Write(p []byte) (int, error) {
	cp := append([]byte(nil), p...)
	c.writes <- cp
	return len(p), nil
}

func (c *writeRecordConn) Close() error { return nil }

func acceptCommands(types ...uint8) ServerInfo {
	info := ServerInfo{
		Dialect:  DialectApple,
		Extended: true,
	}
	for _, msgType := range types {
		info.Commands[int(msgType)/8] |= 0x80 >> (msgType % 8)
	}
	return info
}

func newTestTouchClient(t *testing.T) (*Client, *writeRecordConn) {
	t.Helper()
	conn := &writeRecordConn{writes: make(chan []byte, 32)}
	box := outbox.New()
	writer := outbox.NewWriter(conn)
	ctx, cancel := context.WithCancelCause(context.Background())
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	client := &Client{
		logger:     slog.New(slog.DiscardHandler),
		conn:       conn,
		outbox:     box,
		writer:     writer,
		writerDone: writerDone,
		ctx:        ctx,
		cancel:     cancel,
		info:       acceptCommands(messageHIDReport, 0x17),
		mode:       ModeControl,
		scale:      1,
		inputReady: true,
		layout: &DisplayLayout{
			Current:  1,
			Displays: []Display{{ID: 1, Backing: Rectangle{Width: 1000, Height: 1000}}},
		},
	}
	client.size.Store(uint64(1000)<<32 | 1000)

	t.Cleanup(func() {
		cancel(io.EOF)
		box.Abort(io.EOF)
		<-writerDone
	})
	return client, conn
}

func readWrite(t *testing.T, writes <-chan []byte) []byte {
	t.Helper()
	select {
	case data := <-writes:
		return data
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for write")
		return nil
	}
}

func TestSendTouchesCombinesUpdateAndRelease(t *testing.T) {
	client, conn := newTestTouchClient(t)

	// TouchBegan sends a single 78-byte HID report with 1 active contact.
	if err := client.SendTouches([]Touch{{ID: 1, Phase: TouchBegan, X: 100, Y: 200}}); err != nil {
		t.Fatalf("TouchBegan failed: %v", err)
	}
	began := readWrite(t, conn.writes)
	if len(began) != hidDigitizerMessageSize {
		t.Fatalf("TouchBegan write len = %d, want %d", len(began), hidDigitizerMessageSize)
	}
	if began[0] != messageHIDReport || began[20+1] != 1 {
		t.Fatalf("TouchBegan header/count = (%#x, %d), want (%#x, 1)", began[0], began[20+1], messageHIDReport)
	}

	// TouchEnded with a slight coordinate move must combine update + release into ONE write.
	if err := client.SendTouches([]Touch{{ID: 1, Phase: TouchEnded, X: 120, Y: 230}}); err != nil {
		t.Fatalf("TouchEnded failed: %v", err)
	}
	combined := readWrite(t, conn.writes)
	if len(combined) != 2*hidDigitizerMessageSize {
		t.Fatalf("TouchEnded moved write len = %d, want %d (single combined update+release)", len(combined), 2*hidDigitizerMessageSize)
	}
	update := combined[:hidDigitizerMessageSize]
	release := combined[hidDigitizerMessageSize:]

	if update[0] != messageHIDReport || update[20+1] != 1 {
		t.Fatalf("update report header/count = (%#x, %d), want (%#x, 1)", update[0], update[20+1], messageHIDReport)
	}
	wantX := touchCoordinate(120, 1000)
	wantY := touchCoordinate(230, 1000)
	gotX := binary.LittleEndian.Uint16(update[20+digitizerContactsOffset+1:])
	gotY := binary.LittleEndian.Uint16(update[20+digitizerContactsOffset+3:])
	if gotX != wantX || gotY != wantY {
		t.Fatalf("update coords = (%d,%d), want (%d,%d)", gotX, gotY, wantX, wantY)
	}
	if release[0] != messageHIDReport || release[20+1] != 0 {
		t.Fatalf("release report header/count = (%#x, %d), want (%#x, 0)", release[0], release[20+1], messageHIDReport)
	}

	// No extra second write should have occurred.
	select {
	case extra := <-conn.writes:
		t.Fatalf("unexpected second write of %d bytes", len(extra))
	default:
	}

	// TouchCancelled must also combine cancel update + release into ONE write.
	if err := client.SendTouches([]Touch{{ID: 2, Phase: TouchBegan, X: 50, Y: 50}}); err != nil {
		t.Fatalf("TouchBegan 2 failed: %v", err)
	}
	_ = readWrite(t, conn.writes)
	if err := client.SendTouches([]Touch{{ID: 2, Phase: TouchCancelled, X: 50, Y: 50}}); err != nil {
		t.Fatalf("TouchCancelled failed: %v", err)
	}
	cancelled := readWrite(t, conn.writes)
	if len(cancelled) != 2*hidDigitizerMessageSize {
		t.Fatalf("TouchCancelled write len = %d, want %d", len(cancelled), 2*hidDigitizerMessageSize)
	}
	cancelUpdate := cancelled[:hidDigitizerMessageSize]
	cancelRelease := cancelled[hidDigitizerMessageSize:]
	bit := digitizerContactCancel
	if cancelUpdate[20+bit/8]&(1<<(bit%8)) == 0 {
		t.Fatalf("expected cancel bit set in first report")
	}
	if cancelRelease[20+1] != 0 {
		t.Fatalf("expected 0 contacts in cancel release report, got %d", cancelRelease[20+1])
	}

	// TouchEnded without coordinate change sends only a single 78-byte release report.
	if err := client.SendTouches([]Touch{{ID: 3, Phase: TouchBegan, X: 300, Y: 400}}); err != nil {
		t.Fatalf("TouchBegan 3 failed: %v", err)
	}
	_ = readWrite(t, conn.writes)
	if err := client.SendTouches([]Touch{{ID: 3, Phase: TouchEnded, X: 300, Y: 400}}); err != nil {
		t.Fatalf("TouchEnded stationary failed: %v", err)
	}
	stationaryRelease := readWrite(t, conn.writes)
	if len(stationaryRelease) != hidDigitizerMessageSize || stationaryRelease[20+1] != 0 {
		t.Fatalf("stationary TouchEnded = len %d count %d, want len %d count 0", len(stationaryRelease), stationaryRelease[20+1], hidDigitizerMessageSize)
	}
}

func TestObserveModeClearsActiveTouchContacts(t *testing.T) {
	client, conn := newTestTouchClient(t)

	// Fill all digitizer contact slots.
	touches := make([]Touch, digitizerContactCount)
	for i := range touches {
		touches[i] = Touch{ID: int64(i + 1), Phase: TouchBegan, X: 100 + i*10, Y: 100}
	}
	if err := client.SendTouches(touches); err != nil {
		t.Fatalf("SendTouches(fill) failed: %v", err)
	}
	_ = readWrite(t, conn.writes)
	if client.touch.idle() {
		t.Fatal("expected active touch contacts before observe mode")
	}

	// Switching to observe mode must clear all RFB touch contact slots.
	if err := client.SetMode(ModeObserve); err != nil {
		t.Fatalf("SetMode(ModeObserve) failed: %v", err)
	}
	_ = readWrite(t, conn.writes)
	if !client.touch.idle() {
		t.Fatal("expected RFB touch contacts to be cleared on ModeObserve")
	}

	// Returning to control mode can immediately allocate contacts again.
	if err := client.SetMode(ModeControl); err != nil {
		t.Fatalf("SetMode(ModeControl) failed: %v", err)
	}
	_ = readWrite(t, conn.writes)
	if err := client.SendTouches([]Touch{{ID: 99, Phase: TouchBegan, X: 200, Y: 200}}); err != nil {
		t.Fatalf("SendTouches after returning to ModeControl failed: %v", err)
	}
	if client.touch.idle() {
		t.Fatal("expected new touch contact to be accepted after resuming ModeControl")
	}
}
