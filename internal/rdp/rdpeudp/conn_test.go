package rdpeudp

import (
	"bytes"
	"fmt"
	"io"
	"syscall"
	"testing"
)

func TestIsTransientUDPError(t *testing.T) {
	for _, err := range []error{
		syscall.ENOBUFS, syscall.EHOSTUNREACH, syscall.ENETUNREACH,
		syscall.ENETDOWN, syscall.EHOSTDOWN, syscall.ECONNRESET, syscall.EINTR,
		fmt.Errorf("wrapped: %w", syscall.ENOBUFS),
	} {
		if !isTransientUDPError(err) {
			t.Errorf("isTransientUDPError(%v) = false, want true", err)
		}
	}
	for _, err := range []error{nil, syscall.ECONNREFUSED, syscall.EBADF, syscall.EINVAL} {
		if isTransientUDPError(err) {
			t.Errorf("isTransientUDPError(%v) = true, want false", err)
		}
	}
}

func TestReorderedPayloadSurvivesReceiveBufferReuse(t *testing.T) {
	c := &Conn{version: version3, nextDelivery: 65535, reorder: make(map[uint64][]byte)}
	c.readable.L = &c.access
	packet := []byte("late")
	c.deliver(65537, packet)
	copy(packet, "head")
	c.deliver(65535, packet)
	copy(packet, "gone")
	received := make([]byte, 8)
	if n, err := c.Read(received[:1]); n != 1 || err != nil {
		t.Fatalf("partial read = %d, %v", n, err)
	}
	if _, err := io.ReadFull(c, received[1:]); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(received, []byte("headlate")) {
		t.Fatalf("reordered stream = %q", received)
	}

	c.deliver(65539, []byte("old"))
	c.deliver(65539, []byte("newer"))
	c.deliver(65538, nil)
	received = received[:5]
	if _, err := io.ReadFull(c, received); err != nil || string(received) != "newer" {
		t.Fatalf("retransmitted bytes = %q, %v", received, err)
	}
}
