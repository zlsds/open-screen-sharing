package outbox

import (
	"bytes"
	"context"
	"io"
	"net"
	"testing"
	"time"
)

func TestQueuedInputOrderAndImmediateWake(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	if err := server.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}

	box := New()
	for _, event := range []struct {
		data   byte
		motion bool
	}{
		{1, true}, {2, true}, {3, false}, {4, true}, {5, true}, {6, false},
	} {
		if err := box.Push([]byte{event.data}, event.motion); err != nil {
			t.Fatal(err)
		}
	}
	finished := make(chan error, 1)
	go func() { finished <- NewWriter(client).Run(context.Background(), box) }()
	defer func() {
		box.Close(nil)
		_ = server.Close()
		<-finished
	}()
	wire := make([]byte, 4)
	if _, err := io.ReadFull(server, wire); err != nil {
		t.Fatal(err)
	}
	if want := []byte{2, 3, 5, 6}; !bytes.Equal(wire, want) {
		t.Fatalf("queued input = %v, want %v", wire, want)
	}

	written := make(chan error, 1)
	go func() { written <- box.PushWait([]byte{7}) }()
	if _, err := io.ReadFull(server, wire[:1]); err != nil || wire[0] != 7 {
		t.Fatalf("isolated input = %d, %v", wire[0], err)
	}
	if err := <-written; err != nil {
		t.Fatal(err)
	}
}

func TestOutboxCongestedBacklogCoalescesMotionPreservesClicks(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	if err := server.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}

	box := New()
	finished := make(chan error, 1)
	go func() { finished <- NewWriter(client).Run(context.Background(), box) }()
	defer func() {
		box.Close(nil)
		_ = server.Close()
		<-finished
	}()

	// Block the writer inside client.Write on an unbuffered net.Pipe by pushing a gate byte first.
	if err := box.Push([]byte{0xAA}, false); err != nil {
		t.Fatal(err)
	}
	// Give the writer goroutine a moment to enter conn.Write and block on server read.
	time.Sleep(5 * time.Millisecond)

	// While TCP is backed up, queue 50 moves, click down, 50 drags, click up, key, 50 moves.
	for i := range 50 {
		if err := box.Push([]byte{byte(i)}, true); err != nil {
			t.Fatal(err)
		}
	}
	if err := box.Push([]byte{0xD1}, false); err != nil { // click down
		t.Fatal(err)
	}
	for i := range 50 {
		if err := box.Push([]byte{byte(100 + i)}, true); err != nil {
			t.Fatal(err)
		}
	}
	if err := box.Push([]byte{0xD2}, false); err != nil { // click up
		t.Fatal(err)
	}
	if err := box.Push([]byte{0xE1}, false); err != nil { // key
		t.Fatal(err)
	}
	for i := range 50 {
		if err := box.Push([]byte{byte(200 + i)}, true); err != nil {
			t.Fatal(err)
		}
	}

	want := []byte{0xAA, 49, 0xD1, 149, 0xD2, 0xE1, 249}
	got := make([]byte, len(want))
	if _, err := io.ReadFull(server, got); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("coalesced backlog = %x, want %x", got, want)
	}
}

func TestOutboxWireRetentionCap(t *testing.T) {
	conn := &batchBenchmarkConn{}
	writer := NewWriter(conn)
	large := make([]byte, maxRetainedWire)
	if err := writer.Write([][]byte{large, {1}}); err != nil {
		t.Fatal(err)
	}
	if writer.wire != nil {
		t.Fatalf("writer.wire cap = %d after oversized batch, want released (nil)", cap(writer.wire))
	}
}
