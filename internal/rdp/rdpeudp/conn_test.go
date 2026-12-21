package rdpeudp

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"log/slog"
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
	c.writable.L = &c.access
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
	c.queued = len("one") + len("two")
	c.flush(now)
	if len(c.queue) != 0 || c.queueHead != 0 || cap(c.queue) != 2 || c.queued != 0 {
		t.Fatalf("drained queue = (len=%d, head=%d, cap=%d, queued=%d), want (0, 0, 2, 0)", len(c.queue), c.queueHead, cap(c.queue), c.queued)
	}

	// Partial flush + Write compaction when queueHead > 0 and len == cap.
	c.queue = make([][]byte, 0, 2)
	c.queue = append(c.queue, []byte("p1"), []byte("p2"))
	c.queued = len("p1") + len("p2")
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

func TestExpireRTODeclaresLostAndSendsPTOProbeEvenWhenCwndHalved(t *testing.T) {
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
		maxPayload:       mtu - dataOverhead2,
		congestionWindow: 10 * mtu,
		slowStart:        10 * mtu,
		remoteWindow:     window,
		rto:              300 * time.Millisecond,
		retransmitAt:     now.Add(-time.Millisecond),
		keepAliveAt:      now.Add(keepAlive),
		idleAt:           now.Add(idleTimeout),
		timer:            time.NewTimer(time.Hour),
	}
	defer c.timer.Stop()
	c.writable.L = &c.access
	c.connectUDP2()

	// Populate 10 inflight packets filling cwnd: oldest 2 have timed out (>= oldRTO),
	// remaining 8 were sent recently so inflightBytes (8*mtu) > halved cwnd (5*mtu).
	payload := make([]byte, mtu)
	for i := range 10 {
		sentAt := now.Add(-10 * time.Millisecond)
		if i < 2 {
			sentAt = now.Add(-400 * time.Millisecond)
		}
		c.inflight = append(c.inflight, &outgoing{
			seq:       uint64(i + 1),
			order:     uint64(100 + i),
			data:      payload,
			sent:      sentAt,
			transmits: 1,
		})
		c.inflightBytes += len(payload)
	}
	c.nextOrder = 110

	c.expire()

	if c.retransmits != 2 {
		t.Fatalf("retransmits = %d, want 2 immediate PTO retransmits despite halved cwnd (%d < inflight %d)", c.retransmits, c.congestionWindow, c.inflightBytes)
	}
	if len(c.lost) != 0 {
		t.Fatalf("len(c.lost) = %d, want 0 after PTO flush", len(c.lost))
	}
}

func TestUDP2ReceiveAckPrunesLostAndRejectsZeroChannelSeq(t *testing.T) {
	now := time.Now()
	c := &Conn{
		version:          version3,
		connected:        true,
		start:            now,
		congestionWindow: initialWindow,
		slowStart:        initialWindow,
		remoteWindow:     window,
		rto:              initialRTO,
		reorder:          make(map[uint64][]byte),
	}
	c.readable.L = &c.access
	c.connectUDP2()
	c.nextOrder = 110

	// 1. receiveAckPayload prunes c.lost
	c.lost = []*outgoing{
		{seq: 1, order: 100, data: []byte("a")},
		{seq: 2, order: 102, data: []byte("b")},
		{seq: 3, order: 105, data: []byte("c")},
	}
	c.receiveAckPayload(102, invalidAckTimeGap, now)
	if len(c.lost) != 1 || c.lost[0].order != 105 {
		t.Fatalf("after receiveAckPayload(102), c.lost = %v, want only order 105", c.lost)
	}

	// 2. receiveAckVector prunes c.lost via both base and bitmap/RLE spans
	c.lost = []*outgoing{
		{seq: 3, order: 105, data: []byte("c")},
		{seq: 4, order: 107, data: []byte("d")},
		{seq: 5, order: 108, data: []byte("e")},
	}
	// base = 106, bitmap 0b0000010 acknowledges 106+1 = 107; 105 < base is also acked; 108 remains.
	c.receiveAckVector(106, []byte{0x02}, invalidAckTimeGap, now)
	if len(c.lost) != 1 || c.lost[0].order != 108 {
		t.Fatalf("after receiveAckVector, c.lost = %v, want only order 108", c.lost)
	}

	// 3. receiveDataPayload rejects !dummy && wireChannelSeq == 0
	c.receiveDataPayload(100, 0, []byte("bad"), false, now)
	if len(c.receiveState) != 0 || len(c.reorder) != 0 || c.unacknowledged != 0 {
		t.Fatalf("zero wireChannelSeq mutated state: receiveState=%v reorder=%v unack=%d", c.receiveState, c.reorder, c.unacknowledged)
	}
	// Dummy packet with wireChannelSeq == 0 is allowed (keepalive).
	c.receiveDataPayload(100, 0, []byte{0, 0, 0, 0}, true, now)
	if len(c.receiveState) != 1 || c.unacknowledged != 1 {
		t.Fatalf("dummy packet should be accepted: receiveState=%v unack=%d", c.receiveState, c.unacknowledged)
	}
}

func TestReceiveStateCompactionZeroAllocAndFailCleansReadQueue(t *testing.T) {
	c := &Conn{
		version: version3,
		logger:  slog.New(slog.DiscardHandler),
		done:    make(chan struct{}),
		timer:   time.NewTimer(time.Hour),
		reorder: make(map[uint64][]byte),
	}
	c.readable.L = &c.access
	c.connectUDP2()

	c.receiveState = make([]bool, 16, 64)
	for i := range 16 {
		c.receiveState[i] = i < 10 || i == 15
	}
	origCap := cap(c.receiveState)
	c.advanceReceiveState(10)
	if len(c.receiveState) != 6 || cap(c.receiveState) != origCap || !c.receiveState[5] || c.receiveState[0] {
		t.Fatalf("compacted receiveState = (len=%d, cap=%d, [0]=%v, [5]=%v), want (6, %d, false, true)",
			len(c.receiveState), cap(c.receiveState), c.receiveState[0], c.receiveState[5], origCap)
	}

	// Verify declareLost compacts inflight in-place with 0 allocations.
	p1 := &outgoing{seq: 1, order: 100, data: []byte("a")}
	p2 := &outgoing{seq: 2, order: 101, data: []byte("b")}
	p3 := &outgoing{seq: 3, order: 102, data: []byte("c")}
	c.inflight = make([]*outgoing, 0, 4)
	c.lost = make([]*outgoing, 0, 4)
	allocs := testing.AllocsPerRun(100, func() {
		c.inflight = append(c.inflight[:0], p1, p2, p3)
		c.inflightBytes = 3
		c.lost = c.lost[:0]
		c.recovery = 1000
		c.declareLost(1)
	})
	if allocs != 0 {
		t.Fatalf("declareLost allocs = %v, want 0", allocs)
	}

	// Verify fail(io.EOF) preserves queued unread data so Read() drains it before returning io.EOF,
	// and Close() / non-EOF fail() release remaining queued buffers.
	newConnWithSocket := func() *Conn {
		server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = server.Close() })
		client, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
		if err != nil {
			t.Fatal(err)
		}
		conn := &Conn{
			socket:  client,
			version: version3,
			logger:  slog.New(slog.DiscardHandler),
			done:    make(chan struct{}),
			timer:   time.NewTimer(time.Hour),
			reorder: make(map[uint64][]byte),
		}
		conn.readable.L = &conn.access
		conn.connectUDP2()
		return conn
	}

	// (a) fail(io.EOF) preserves queued data for Read(), then returns io.EOF.
	eofConn := newConnWithSocket()
	eofConn.deliver(1, []byte("queued1"))
	eofConn.deliver(2, []byte("queued2"))
	if len(eofConn.readQueue) != 2 {
		t.Fatalf("readQueue len = %d, want 2", len(eofConn.readQueue))
	}
	eofConn.fail(io.EOF)
	if len(eofConn.readQueue) != 2 {
		t.Fatalf("after fail(io.EOF), readQueue len = %d, want 2 preserved", len(eofConn.readQueue))
	}
	var got []byte
	tmp := make([]byte, 32)
	for {
		n, err := eofConn.Read(tmp)
		if n > 0 {
			got = append(got, tmp[:n]...)
		}
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			t.Fatalf("Read after fail(io.EOF) unexpected err = %v", err)
		}
	}
	if string(got) != "queued1queued2" {
		t.Fatalf("Read after fail(io.EOF) = %q, want %q", string(got), "queued1queued2")
	}
	if len(eofConn.readQueue) != 0 || eofConn.readHead != 0 || eofConn.readOffset != 0 {
		t.Fatalf("after draining EOF queue, readQueue=%v head=%d offset=%d", eofConn.readQueue, eofConn.readHead, eofConn.readOffset)
	}

	// (a2) Close() after fail(io.EOF) releases any remaining unread queued buffers.
	eofCloseConn := newConnWithSocket()
	eofCloseConn.deliver(1, []byte("unread"))
	eofCloseConn.fail(io.EOF)
	if len(eofCloseConn.readQueue) != 1 {
		t.Fatalf("after fail(io.EOF), readQueue len = %d, want 1", len(eofCloseConn.readQueue))
	}
	_ = eofCloseConn.Close()
	if eofCloseConn.readQueue != nil || eofCloseConn.readHead != 0 || eofCloseConn.readOffset != 0 {
		t.Fatalf("after Close() following EOF, readQueue=%v head=%d offset=%d, want nil/0/0",
			eofCloseConn.readQueue, eofCloseConn.readHead, eofCloseConn.readOffset)
	}

	// (b) Non-EOF fail() (and Close()) immediately releases queued buffers.
	errConn := newConnWithSocket()
	errConn.deliver(1, []byte("drop1"))
	errConn.deliver(2, []byte("drop2"))
	errConn.fail(net.ErrClosed)
	if errConn.readQueue != nil || errConn.readHead != 0 || errConn.readOffset != 0 {
		t.Fatalf("after fail(net.ErrClosed), readQueue=%v head=%d offset=%d, want nil/0/0",
			errConn.readQueue, errConn.readHead, errConn.readOffset)
	}
	if n, err := errConn.Read(tmp); n != 0 || !errors.Is(err, net.ErrClosed) {
		t.Fatalf("Read after fail(net.ErrClosed) = (%d, %v), want (0, net.ErrClosed)", n, err)
	}
}

func BenchmarkUDP2ReceiveAckVectorZeroAlloc(b *testing.B) {
	now := time.Now()
	c := &Conn{
		version:          version3,
		connected:        true,
		start:            now,
		congestionWindow: 100 * mtu,
		slowStart:        100 * mtu,
		remoteWindow:     window,
		rto:              initialRTO,
		recovery:         100000,
	}
	c.connectUDP2()
	c.nextOrder = 260
	// Mix of RLE received, RLE missing, and bitmap entries.
	vector := []byte{0xC0 | 32, 0x80 | 8, 0x55, 0x7F, 0xC0 | 40, 0x2A}
	packets := make([]*outgoing, 128)
	for i := range packets {
		packets[i] = &outgoing{
			seq:       uint64(i + 1),
			order:     uint64(100 + i),
			data:      make([]byte, 100),
			sent:      now.Add(-20 * time.Millisecond),
			transmits: 1,
		}
	}
	c.inflight = make([]*outgoing, 0, len(packets))
	b.ReportAllocs()
	for b.Loop() {
		c.inflight = append(c.inflight[:0], packets...)
		c.inflightBytes = len(packets) * 100
		c.lost = c.lost[:0]
		c.highestAckedOrder = 0
		c.receiveAckVector(110, vector, 2, now)
	}
}
