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
