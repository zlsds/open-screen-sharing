package outbox

import (
	"bytes"
	"context"
	"io"
	"net"
	"sync/atomic"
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

func TestOutboxPriorityPreemptsBulk(t *testing.T) {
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

	// Block the writer inside conn.Write on the unbuffered pipe.
	if err := box.Push([]byte{0xAA}, false); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		box.access.Lock()
		empty := len(box.priority) == 0
		box.access.Unlock()
		if empty {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("writer did not pick up gate message")
		}
		time.Sleep(time.Millisecond)
	}

	// Queue two bulk messages (e.g. filecopy chunks) first, then interactive input.
	bulk1Done := make(chan error, 1)
	bulk2Done := make(chan error, 1)
	go func() { bulk1Done <- box.PushWait([]byte{0xB1}) }()
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("bulk1 did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}
	go func() { bulk2Done <- box.PushWait([]byte{0xB2}) }()
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("bulk2 did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}

	// Push interactive input AFTER both bulk chunks are already waiting.
	if err := box.Push([]byte{0x01}, true); err != nil {
		t.Fatal(err)
	}
	if err := box.Push([]byte{0x02}, true); err != nil {
		t.Fatal(err)
	}
	if err := box.Push([]byte{0xC1}, false); err != nil {
		t.Fatal(err)
	}

	// Read gate + priority batch first: interactive input must preempt BOTH bulk items.
	got := make([]byte, 3)
	if _, err := io.ReadFull(server, got); err != nil {
		t.Fatal(err)
	}
	if want := []byte{0xAA, 0x02, 0xC1}; !bytes.Equal(got, want) {
		t.Fatalf("priority before bulk = %x, want %x", got, want)
	}

	// Wait for writer to take bulk1 and block writing it; then push another interactive event.
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("writer did not take bulk1")
		}
		time.Sleep(time.Millisecond)
	}
	if err := box.Push([]byte{0xC2}, false); err != nil {
		t.Fatal(err)
	}

	// Reading bulk1 unblocks the writer; it must send C2 BEFORE bulk2!
	rest := make([]byte, 3)
	if _, err := io.ReadFull(server, rest); err != nil {
		t.Fatal(err)
	}
	if want := []byte{0xB1, 0xC2, 0xB2}; !bytes.Equal(rest, want) {
		t.Fatalf("interleaved priority/bulk = %x, want %x", rest, want)
	}
	if err := <-bulk1Done; err != nil {
		t.Fatalf("bulk1 err = %v", err)
	}
	if err := <-bulk2Done; err != nil {
		t.Fatalf("bulk2 err = %v", err)
	}
}

func TestOutboxCloseDrainsPriorityAndBulk(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	if err := server.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}

	box := New()
	bulkDone := make(chan error, 1)
	go func() { bulkDone <- box.PushWait([]byte{0xB1}) }()
	deadline := time.Now().Add(time.Second)
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("bulk did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}
	if err := box.Push([]byte{0xA1}, false); err != nil {
		t.Fatal(err)
	}
	box.Close(nil)

	finished := make(chan error, 1)
	go func() { finished <- NewWriter(client).Run(context.Background(), box) }()

	got := make([]byte, 2)
	if _, err := io.ReadFull(server, got); err != nil {
		t.Fatal(err)
	}
	if want := []byte{0xA1, 0xB1}; !bytes.Equal(got, want) {
		t.Fatalf("drained close = %x, want %x", got, want)
	}
	if err := <-bulkDone; err != nil {
		t.Fatalf("bulkDone err = %v", err)
	}
	if err := <-finished; err != nil {
		t.Fatalf("writer err = %v", err)
	}
}

func TestOutboxAbortUnblocksBulkWaiters(t *testing.T) {
	box := New()
	bulkDone := make(chan error, 1)
	go func() { bulkDone <- box.PushWait([]byte{0xB1}) }()
	deadline := time.Now().Add(time.Second)
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("bulk did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}
	box.Abort(io.ErrClosedPipe)
	if err := <-bulkDone; err != io.ErrClosedPipe {
		t.Fatalf("bulkDone err = %v, want io.ErrClosedPipe", err)
	}
	if err := box.Push([]byte{1}, false); err != io.ErrClosedPipe {
		t.Fatalf("Push after Abort err = %v, want io.ErrClosedPipe", err)
	}
	if err := box.PushWait([]byte{1}); err != io.ErrClosedPipe {
		t.Fatalf("PushWait after Abort err = %v, want io.ErrClosedPipe", err)
	}
}

func TestOutboxBulkHeadCompactionAndAbort(t *testing.T) {
	box := New()
	// Enqueue 4 bulk items directly through PushWait goroutines and dequeue via take().
	const n = 4
	errs := make([]chan error, n)
	for i := range n {
		errs[i] = make(chan error, 1)
		msg := []byte{byte(i + 1)}
		go func(ch chan error, m []byte) { ch <- box.PushWait(m) }(errs[i], msg)
	}
	deadline := time.Now().Add(time.Second)
	for {
		box.access.Lock()
		queued := box.bulkLen()
		box.access.Unlock()
		if queued == n {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("bulk items did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}

	// Dequeue 2 items: bulkHead should advance O(1) to 2 and zero consumed slots.
	var got []byte
	for range 2 {
		msgs, waiters, _, _ := box.take(nil, nil)
		if len(msgs) != 1 || len(waiters) != 1 {
			t.Fatalf("take() = (%d msgs, %d waiters), want (1, 1)", len(msgs), len(waiters))
		}
		got = append(got, msgs[0][0])
		waiters[0] <- nil
	}
	box.access.Lock()
	if box.bulkHead != 2 || box.bulk[0] != nil || box.bulk[1] != nil || box.bulkWaiters[0] != nil || box.bulkWaiters[1] != nil {
		box.access.Unlock()
		t.Fatalf("expected bulkHead=2 with nil cleared slots, got head=%d", box.bulkHead)
	}
	box.access.Unlock()

	// Abort remaining 2 items: must wake only the 2 remaining waiters without panicking.
	box.Abort(io.ErrUnexpectedEOF)
	var okCount, errCount int
	for _, ch := range errs {
		err := <-ch
		if err == nil {
			okCount++
		} else if err == io.ErrUnexpectedEOF {
			errCount++
		} else {
			t.Fatalf("unexpected waiter err %v", err)
		}
	}
	if okCount != 2 || errCount != 2 || len(got) != 2 {
		t.Fatalf("ok=%d err=%d got=%v, want 2/2", okCount, errCount, got)
	}
}

func TestOutboxPushWaitIfSkipsStaleBulkItem(t *testing.T) {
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

	// Block the writer inside conn.Write on the unbuffered pipe.
	if err := box.Push([]byte{0xAA}, false); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		box.access.Lock()
		empty := len(box.priority) == 0
		box.access.Unlock()
		if empty {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("writer did not pick up gate message")
		}
		time.Sleep(time.Millisecond)
	}

	var gen atomic.Uint64
	gen.Store(1)

	staleDone := make(chan error, 1)
	go func() {
		staleDone <- box.PushWaitIf([]byte{0xB1}, func() bool {
			return gen.Load() == 1
		})
	}()
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("stale bulk item did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}

	// Supersede gen and push a newer priority item + a valid bulk item.
	gen.Store(2)
	if err := box.Push([]byte{0xC1}, false); err != nil {
		t.Fatal(err)
	}
	freshDone := make(chan error, 1)
	go func() {
		freshDone <- box.PushWaitIf([]byte{0xB2}, func() bool {
			return gen.Load() == 2
		})
	}()
	for {
		box.access.Lock()
		n := box.bulkLen()
		box.access.Unlock()
		if n == 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("fresh bulk item did not enqueue")
		}
		time.Sleep(time.Millisecond)
	}

	// Unblock by reading: gate (0xAA), priority (0xC1), then fresh bulk (0xB2). Stale 0xB1 MUST be skipped.
	got := make([]byte, 3)
	if _, err := io.ReadFull(server, got); err != nil {
		t.Fatal(err)
	}
	if want := []byte{0xAA, 0xC1, 0xB2}; !bytes.Equal(got, want) {
		t.Fatalf("wire bytes = %x, want %x (stale 0xB1 must be skipped)", got, want)
	}
	if err := <-staleDone; err != nil {
		t.Fatalf("stale PushWaitIf err = %v, want nil", err)
	}
	if err := <-freshDone; err != nil {
		t.Fatalf("fresh PushWaitIf err = %v, want nil", err)
	}
}
