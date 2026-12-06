package rdpeudp

import (
	"bytes"
	"fmt"
	"io"
	"net"
	"syscall"
	"testing"
	"time"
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

func TestSendBufferReuseUDP1AndUDP2(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if err := server.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}

	now := time.Now()
	buf := make([]byte, mtu)

	// UDP1
	c1 := &Conn{socket: client, version: version2, start: now}
	c1.connectUDP1(window)
	c1.receiveState = []bool{true, true}
	c1.receiveHighest = c1.receiveBase + 1
	c1.unacknowledged = 2
	for range 3 {
		c1.sendDatagram(&outgoing{seq: 1, data: []byte("abc")}, now)
		n, _, err := server.ReadFromUDP(buf)
		if err != nil || n < headerLength {
			t.Fatalf("UDP1 read = %d, %v", n, err)
		}
	}

	// UDP2
	c2 := &Conn{socket: client, version: version3, start: now}
	c2.connectUDP2()
	for i := range 3 {
		c2.receiveState = []bool{true, true}
		c2.receiveHighest = c2.receiveBase + 1
		c2.highestArrival = now
		c2.arrivals = []arrival{{seq: c2.receiveBase, at: now}, {seq: c2.receiveBase + 1, at: now}}
		c2.unacknowledged = 2
		c2.sendPacket(&outgoing{order: uint64(100 + i), seq: uint64(1 + i), data: []byte("xyz")}, now)
		n, _, err := server.ReadFromUDP(buf)
		if err != nil || n < 1+shortPacketLength {
			t.Fatalf("UDP2 read = %d, %v", n, err)
		}
	}
}

func TestFlushQueueAndLostReclaimBackingMemory(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	now := time.Now()
	c := &Conn{
		socket:           client,
		version:          version3,
		connected:        true,
		start:            now,
		maxPayload:       16,
		congestionWindow: initialWindow,
		remoteWindow:     window,
		rto:              initialRTO,
		keepAliveAt:      now.Add(keepAlive),
		timer:            time.NewTimer(time.Hour),
	}
	defer c.timer.Stop()
	c.connectUDP2()

	// Drain lost slice and verify backing array is released (nil, cap == 0).
	c.lost = []*outgoing{
		{seq: 1, data: []byte("a")},
		{seq: 2, data: []byte("b")},
	}
	c.flush(now)
	if len(c.lost) != 0 || cap(c.lost) != 0 {
		t.Fatalf("drained lost = (len=%d, cap=%d), want (0, 0)", len(c.lost), cap(c.lost))
	}

	// Drain outbound queue via head index and verify slice resets to index 0 with reusable capacity.
	c.queue = make([][]byte, 0, 2)
	c.queue = append(c.queue, []byte("one"), []byte("two"))
	c.flush(now)
	if len(c.queue) != 0 || c.queueHead != 0 || cap(c.queue) != 2 {
		t.Fatalf("drained queue = (len=%d, head=%d, cap=%d), want (0, 0, 2)", len(c.queue), c.queueHead, cap(c.queue))
	}

	// Partial flush + Write compaction when queueHead > 0 and len == cap.
	c.queue = make([][]byte, 0, 2)
	c.queue = append(c.queue, []byte("p1"), []byte("p2"))
	c.congestionWindow = 2
	c.inflightBytes = 0
	c.flush(now)
	if c.queueHead != 1 || len(c.queue) != 2 {
		t.Fatalf("partial flush = (head=%d, len=%d), want (1, 2)", c.queueHead, len(c.queue))
	}
	if _, err := c.Write([]byte("p3")); err != nil {
		t.Fatal(err)
	}
	if c.queueHead != 0 || len(c.queue) != 2 || cap(c.queue) != 2 {
		t.Fatalf("compacted queue = (head=%d, len=%d, cap=%d), want (0, 2, 2)", c.queueHead, len(c.queue), cap(c.queue))
	}
}
