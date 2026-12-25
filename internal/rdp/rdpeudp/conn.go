package rdpeudp

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"io"
	"log/slog"
	"math"
	"math/rand/v2"
	"net"
	"os"
	"slices"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/udpbatch"

	"github.com/sagernet/sing/common/buf"
	E "github.com/sagernet/sing/common/exceptions"
)

const (
	flagSYN   = 0x0001
	flagACK   = 0x0004
	flagSYNEX = 0x1000

	synExVersionInfoValid = 0x0001
	version1              = 0x0001
	version2              = 0x0002
	version3              = 0x0101

	headerLength  = 8
	synDataLength = 8

	mtu               = 1232
	window            = 256
	sendBuffer        = window * mtu
	socketReadBuffer  = 8 << 20
	receiveBatchSize  = 16
	receivePacketSize = 2 * mtu

	initialRTO       = time.Second
	minimumRTO       = 80 * time.Millisecond
	minimumRTO1      = 150 * time.Millisecond
	maximumRTO       = 16 * time.Second
	rackMinThreshold = 25 * time.Millisecond
	handshakeRetries = 5
	keepAlive        = 4 * time.Second
	idleTimeout      = 65 * time.Second
	ackDelayMinimum  = 10 * time.Millisecond
	ackDelayMaximum  = 100 * time.Millisecond
	reorderThreshold = 3
	initialWindow    = 10 * mtu
	minimumWindow    = 2 * mtu
)

type outgoing struct {
	seq       uint64
	order     uint64
	data      []byte
	sent      time.Time
	transmits int
}

type arrival struct {
	seq uint64
	at  time.Time
}

type Conn struct {
	socket      *net.UDPConn
	logger      *slog.Logger
	established chan struct{}
	done        chan struct{}
	timer       *time.Timer

	access   sync.Mutex
	readable sync.Cond
	writable sync.Cond
	err      error

	start            time.Time
	localISN         uint32
	remoteISN        uint32
	version          uint16
	connected        bool
	handshake        []byte
	handshakeSent    time.Time
	handshakeRetries int
	maxPayload       int
	floorRTO         time.Duration

	srtt         time.Duration
	rttvar       time.Duration
	latestRTT    time.Duration
	rto          time.Duration
	retransmitAt time.Time
	lossAt       time.Time
	keepAliveAt  time.Time
	idleAt       time.Time
	ackAt        time.Time
	ackSince     time.Time

	nextSeq           uint64
	nextOrder         uint64
	nextCoded         uint32
	queue             [][]byte
	queueHead         int
	queued            int
	inflight          []*outgoing
	lost              []*outgoing
	inflightBytes     int
	ptoProbes         int
	congestionWindow  int
	slowStart         int
	avoidance         int
	recovery          uint64
	highestAckedOrder uint64
	congestionReduced bool
	remoteWindow      int
	sinceAckOfAcks    int
	ackOfAcksSent     uint64
	peerBase          uint64

	receiveBase    uint64
	receiveState   []bool
	receiveHighest uint64
	highestArrival time.Time
	arrivals       []arrival
	nextDelivery   uint64
	reorder        map[uint64][]byte
	readQueue      [][]byte
	readHead       int
	readOffset     int
	unacknowledged int
	ackEvery       int
	ackTimeout     time.Duration
	ackNow         bool

	sentPackets      uint64
	retransmits      uint64
	receivedPackets  uint64
	sequencedPackets uint64
	missedPackets    uint64

	sendBuf []byte

	writeAccess sync.Mutex
	txBuffered  bool
	txBuf       []byte
	txLens      []int
	txDrainBuf  []byte
	txDrainLens []int
}

func setReadBufferBestEffort(conn *net.UDPConn, target int) {
	const minBuffer = 256 << 10
	for size := target; size >= minBuffer; size /= 2 {
		if conn.SetReadBuffer(size) == nil {
			return
		}
	}
	_ = conn.SetReadBuffer(target)
}

func Dial(ctx context.Context, address string, cookie []byte, logger *slog.Logger) (*Conn, error) {
	dialer := net.Dialer{Control: func(network, address string, raw syscall.RawConn) error {
		return raw.Control(configureSocket)
	}}
	conn, err := dialer.DialContext(ctx, "udp", address)
	if err != nil {
		return nil, err
	}
	socket := conn.(*net.UDPConn)
	setReadBufferBestEffort(socket, socketReadBuffer)
	now := time.Now()
	c := &Conn{
		socket:           socket,
		logger:           logger,
		established:      make(chan struct{}),
		done:             make(chan struct{}),
		start:            now,
		localISN:         rand.Uint32(),
		floorRTO:         minimumRTO,
		rto:              initialRTO,
		congestionWindow: initialWindow,
		slowStart:        math.MaxInt,
		remoteWindow:     window,
		reorder:          make(map[uint64][]byte),
	}
	c.readable.L = &c.access
	c.writable.L = &c.access
	c.handshake = binary.BigEndian.AppendUint32(nil, math.MaxUint32)
	c.handshake = binary.BigEndian.AppendUint16(c.handshake, window)
	c.handshake = binary.BigEndian.AppendUint16(c.handshake, flagSYN|flagSYNEX)
	c.handshake = binary.BigEndian.AppendUint32(c.handshake, c.localISN)
	c.handshake = binary.BigEndian.AppendUint16(c.handshake, mtu)
	c.handshake = binary.BigEndian.AppendUint16(c.handshake, mtu)
	c.handshake = binary.BigEndian.AppendUint16(c.handshake, synExVersionInfoValid)
	c.handshake = binary.BigEndian.AppendUint16(c.handshake, version3)
	hash := sha256.Sum256(cookie)
	// rdpbase.dll of Windows 11 26200 compares the cookie hash with the SHA-256 digest taken as eight
	// little-endian 32-bit words, so the bytes of each word go out reversed, and silently drops a SYN
	// whose hash does not match instead of falling back to version 2.
	for word := range slices.Chunk(hash[:], 4) {
		slices.Reverse(word)
	}
	c.handshake = append(c.handshake, hash[:]...)
	c.handshake = append(c.handshake, make([]byte, mtu-len(c.handshake))...)
	c.access.Lock()
	c.timer = time.AfterFunc(c.rto, c.expire)
	c.handshakeSent = now
	c.retransmitAt = now.Add(c.rto)
	c.idleAt = now.Add(idleTimeout)
	c.txBuffered = true
	c.write(c.handshake)
	c.txBuffered = false
	c.access.Unlock()
	c.drainWrites()
	go c.receive()
	select {
	case <-c.established:
		return c, nil
	case <-c.done:
		return nil, c.err
	case <-ctx.Done():
		_ = c.Close()
		return nil, ctx.Err()
	}
}

func (c *Conn) Read(b []byte) (int, error) {
	c.access.Lock()
	defer c.access.Unlock()
	for c.readHead == len(c.readQueue) {
		if c.err != nil {
			return 0, c.err
		}
		c.readable.Wait()
	}
	packet := c.readQueue[c.readHead]
	n := copy(b, packet[c.readOffset:])
	c.readOffset += n
	if c.readOffset == len(packet) {
		_ = buf.Put(packet)
		c.readQueue[c.readHead] = nil
		c.readHead++
		c.readOffset = 0
		if c.readHead == len(c.readQueue) {
			c.readHead = 0
			c.readQueue = c.readQueue[:0]
		}
	}
	return n, nil
}

func (c *Conn) Write(b []byte) (int, error) {
	c.access.Lock()
	if len(b) == 0 {
		err := c.err
		c.access.Unlock()
		return 0, err
	}
	for c.err == nil && c.queued >= sendBuffer {
		c.writable.Wait()
	}
	if c.err != nil {
		err := c.err
		c.access.Unlock()
		return 0, err
	}
	for chunk := range slices.Chunk(b, c.maxPayload) {
		if c.queueHead > 0 && len(c.queue) == cap(c.queue) {
			c.queue = slices.Delete(c.queue, 0, c.queueHead)
			c.queueHead = 0
		}
		c.queue = append(c.queue, slices.Clone(chunk))
	}
	c.queued += len(b)
	now := time.Now()
	c.txBuffered = true
	c.flush(now)
	c.txBuffered = false
	c.arm(now)
	hasTx := len(c.txLens) > 0
	c.access.Unlock()
	if hasTx {
		c.drainWrites()
	}
	return len(b), nil
}

func (c *Conn) Close() error {
	c.access.Lock()
	defer c.access.Unlock()
	c.fail(net.ErrClosed)
	c.clearReadQueueLocked()
	return nil
}

func (c *Conn) LocalAddr() net.Addr {
	return c.socket.LocalAddr()
}

func (c *Conn) RemoteAddr() net.Addr {
	return c.socket.RemoteAddr()
}

func (c *Conn) SetDeadline(time.Time) error {
	return os.ErrNoDeadline
}

func (c *Conn) SetReadDeadline(time.Time) error {
	return os.ErrNoDeadline
}

func (c *Conn) SetWriteDeadline(time.Time) error {
	return os.ErrNoDeadline
}

func (c *Conn) RoundTrip() time.Duration {
	c.access.Lock()
	defer c.access.Unlock()
	return c.srtt
}

func (c *Conn) Packets() (expected, missed uint64) {
	c.access.Lock()
	defer c.access.Unlock()
	return c.sequencedPackets, c.missedPackets
}

func (c *Conn) clearReadQueueLocked() {
	for i := c.readHead; i < len(c.readQueue); i++ {
		if len(c.readQueue[i]) > 0 {
			_ = buf.Put(c.readQueue[i])
		}
		c.readQueue[i] = nil
	}
	c.readQueue = nil
	c.readHead = 0
	c.readOffset = 0
}

func (c *Conn) fail(err error) {
	if c.err != nil {
		return
	}
	c.err = err
	c.lossAt = time.Time{}
	c.txBuf = c.txBuf[:0]
	c.txLens = c.txLens[:0]
	close(c.done)
	c.timer.Stop()
	for _, packet := range c.reorder {
		if len(packet) > 0 {
			_ = buf.Put(packet)
		}
	}
	clear(c.reorder)
	if !errors.Is(err, io.EOF) {
		c.clearReadQueueLocked()
	}
	_ = c.socket.Close()
	c.readable.Broadcast()
	c.writable.Broadcast()
	c.logger.Debug("close the UDP transport", "error", err, "version", c.version, "sent", c.sentPackets, "retransmitted", c.retransmits, "received", c.receivedPackets, "rtt", c.srtt)
}

func (c *Conn) write(datagram []byte) {
	if c.txBuffered {
		c.txBuf = append(c.txBuf, datagram...)
		c.txLens = append(c.txLens, len(datagram))
		return
	}
	c.writeDirect(datagram)
}

func (c *Conn) writeDirect(datagram []byte) {
	_, err := c.socket.Write(datagram)
	if err != nil {
		c.logger.Debug("send a UDP datagram", "error", err)
	}
}

func (c *Conn) drainWrites() {
	c.writeAccess.Lock()
	defer c.writeAccess.Unlock()
	for {
		c.access.Lock()
		if len(c.txLens) == 0 || c.err != nil {
			c.txBuf = c.txBuf[:0]
			c.txLens = c.txLens[:0]
			c.access.Unlock()
			return
		}
		c.txDrainBuf, c.txBuf = c.txBuf, c.txDrainBuf[:0]
		c.txDrainLens, c.txLens = c.txLens, c.txDrainLens[:0]
		c.access.Unlock()

		offset := 0
		for _, n := range c.txDrainLens {
			c.writeDirect(c.txDrainBuf[offset : offset+n])
			offset += n
		}
		if cap(c.txDrainBuf) > 256<<10 {
			c.txDrainBuf = nil
		} else {
			c.txDrainBuf = c.txDrainBuf[:0]
		}
		c.txDrainLens = c.txDrainLens[:0]
	}
}

func isTransientUDPError(err error) bool {
	return errors.Is(err, syscall.ENOBUFS) ||
		errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.ENETDOWN) ||
		errors.Is(err, syscall.EHOSTDOWN) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.EINTR)
}

func (c *Conn) receive() {
	batch, ok := udpbatch.New(c.socket, receivePacketSize, receiveBatchSize)
	if !ok {
		c.receiveSingle()
		return
	}
	defer batch.Release()
	for {
		datagrams, err := batch.Read()
		now := time.Now()
		transient := err != nil && isTransientUDPError(err)
		c.access.Lock()
		c.txBuffered = true
		received, flushPending := false, false
		for _, datagram := range datagrams {
			if c.err != nil {
				break
			}
			if c.receiveOne(datagram, now) {
				received, flushPending = true, true
				// Honor the negotiated ACK count and prompt loss feedback even
				// when the kernel returns several datagrams at once.
				if c.ackNow || c.unacknowledged > 0 && c.unacknowledged >= c.ackEvery {
					c.flush(now)
					flushPending = false
				}
			}
		}
		if err != nil && !transient {
			c.fail(err)
		}
		if received && c.err == nil {
			if flushPending {
				c.flush(now)
			}
			c.arm(time.Now())
		}
		c.txBuffered = false
		closed := c.err != nil
		hasTx := len(c.txLens) > 0
		c.access.Unlock()
		batch.Release()
		if hasTx && !closed {
			c.drainWrites()
		}
		if closed {
			return
		}
		if transient {
			select {
			case <-c.done:
				return
			case <-time.After(ackDelayMinimum):
			}
		}
	}
}

func (c *Conn) receiveSingle() {
	buffer := make([]byte, receivePacketSize)
	for {
		n, err := c.socket.Read(buffer)
		now := time.Now()
		transient := err != nil && isTransientUDPError(err)
		c.access.Lock()
		c.txBuffered = true
		if err != nil && !transient {
			c.fail(err)
		}
		if c.err == nil && err == nil && c.receiveOne(buffer[:n], now) {
			c.flush(now)
			c.arm(now)
		}
		c.txBuffered = false
		closed := c.err != nil
		hasTx := len(c.txLens) > 0
		c.access.Unlock()
		if hasTx && !closed {
			c.drainWrites()
		}
		if closed {
			return
		}
		if transient {
			select {
			case <-c.done:
				return
			case <-time.After(ackDelayMinimum):
			}
		}
	}
}

func (c *Conn) receiveOne(datagram []byte, now time.Time) bool {
	if len(datagram) < headerLength {
		return false
	}
	c.idleAt = now.Add(idleTimeout)
	switch {
	case !c.connected:
		c.receiveSynAck(datagram, now)
	case c.synAckRepeated(datagram):
		if c.version != version3 {
			c.write(c.handshake)
		}
	case c.version == version3:
		c.receivePacket(datagram, now)
	case binary.BigEndian.Uint16(datagram[6:])&flagSYN == 0:
		c.receiveDatagram(datagram, now)
	}
	return true
}

func (c *Conn) receiveSynAck(datagram []byte, now time.Time) {
	receiveWindow := binary.BigEndian.Uint16(datagram[4:])
	flags := binary.BigEndian.Uint16(datagram[6:])
	if flags&(flagSYN|flagACK) != flagSYN|flagACK || len(datagram) < headerLength+synDataLength || binary.BigEndian.Uint32(datagram) != c.localISN {
		return
	}
	synData := datagram[headerLength:]
	remoteISN := binary.BigEndian.Uint32(synData)
	negotiated := min(int(binary.BigEndian.Uint16(synData[4:])), int(binary.BigEndian.Uint16(synData[6:])), mtu)
	extension := synData[synDataLength:]
	version := uint16(version1)
	if flags&flagSYNEX != 0 && len(extension) >= 4 && binary.BigEndian.Uint16(extension)&synExVersionInfoValid != 0 {
		version = binary.BigEndian.Uint16(extension[2:])
	}
	overhead := dataOverhead
	switch version {
	case version1:
		c.floorRTO = minimumRTO1
	case version2:
	case version3:
		overhead = dataOverhead2
	default:
		c.fail(E.New("rdpeudp: the server selected unsupported protocol version 0x", strconv.FormatUint(uint64(version), 16)))
		return
	}
	if negotiated <= overhead {
		c.fail(E.New("rdpeudp: the server MTU of ", negotiated, " bytes is too small"))
		return
	}
	if c.handshakeRetries == 0 {
		c.sample(now.Sub(c.handshakeSent))
	}
	c.version = version
	c.remoteISN = remoteISN
	c.maxPayload = negotiated - overhead
	c.connected = true
	c.retransmitAt = time.Time{}
	c.keepAliveAt = now.Add(keepAlive)
	if version == version3 {
		c.connectUDP2()
	} else {
		c.connectUDP1(receiveWindow)
	}
	close(c.established)
	c.logger.Debug("connect the UDP transport", "version", version, "rtt", c.srtt, "mtu", negotiated, "server_window", receiveWindow)
}

func (c *Conn) synAckRepeated(datagram []byte) bool {
	return len(datagram) >= headerLength+synDataLength &&
		binary.BigEndian.Uint32(datagram) == c.localISN &&
		binary.BigEndian.Uint16(datagram[6:])&(flagSYN|flagACK) == flagSYN|flagACK &&
		binary.BigEndian.Uint32(datagram[headerLength:]) == c.remoteISN
}

func (c *Conn) acknowledge(received func(p *outgoing) bool) *outgoing {
	var newly int
	var newest *outgoing
	inflight := c.inflight[:0]
	for _, p := range c.inflight {
		if !received(p) {
			inflight = append(inflight, p)
			continue
		}
		newly += len(p.data)
		c.highestAckedOrder = max(c.highestAckedOrder, p.order)
		if newest == nil || p.order > newest.order {
			newest = p
		}
	}
	clear(c.inflight[len(inflight):])
	c.inflight = inflight
	if newly > 0 {
		c.inflightBytes -= newly
		c.ptoProbes = 0
		if c.congestionWindow < c.slowStart {
			c.congestionWindow += newly
		} else {
			c.avoidance += newly
			if c.avoidance >= c.congestionWindow {
				c.avoidance -= c.congestionWindow
				c.congestionWindow += mtu
			}
		}
		c.retransmitAt = time.Time{}
	}
	return newest
}

func (c *Conn) rackLossDelay() time.Duration {
	rtt := max(c.srtt, c.latestRTT)
	if rtt == 0 {
		return c.rto
	}
	return max(rtt*9/8, rackMinThreshold)
}

func (c *Conn) detectLoss(now time.Time) {
	lossDelay := c.rackLossDelay()
	rtoThreshold := c.rto * 5 / 4
	lastLost := -1
	for i, p := range c.inflight {
		if c.highestAckedOrder >= p.order+reorderThreshold ||
			(p.order < c.highestAckedOrder && now.Sub(p.sent) >= lossDelay) ||
			now.Sub(p.sent) > rtoThreshold {
			lastLost = i
		}
	}
	if lastLost >= 0 {
		c.declareLost(lastLost + 1)
	}
	if len(c.inflight) > 0 && c.inflight[0].order < c.highestAckedOrder {
		c.lossAt = c.inflight[0].sent.Add(lossDelay)
	} else {
		c.lossAt = time.Time{}
	}
	c.updateRetransmit(now)
}

func (c *Conn) declareLost(count int) {
	firstOrder := c.inflight[0].order
	for _, p := range c.inflight[:count] {
		c.inflightBytes -= len(p.data)
		c.lost = append(c.lost, p)
	}
	remaining := copy(c.inflight, c.inflight[count:])
	clear(c.inflight[remaining:])
	c.inflight = c.inflight[:remaining]
	if firstOrder >= c.recovery {
		c.recovery = c.nextOrder
		c.reduce()
	}
}

func (c *Conn) advanceReceiveState(n uint64) {
	if n == 0 {
		return
	}
	if n >= uint64(len(c.receiveState)) {
		c.receiveState = c.receiveState[:0]
	} else {
		remaining := copy(c.receiveState, c.receiveState[n:])
		c.receiveState = c.receiveState[:remaining]
	}
	c.receiveBase += n
}

func (c *Conn) reduce() {
	c.slowStart = max(c.congestionWindow/2, minimumWindow)
	c.congestionWindow = c.slowStart
	c.avoidance = 0
}

func (c *Conn) updateRetransmit(now time.Time) {
	if len(c.inflight) == 0 && len(c.lost) == 0 {
		c.retransmitAt = time.Time{}
		c.lossAt = time.Time{}
	} else if c.retransmitAt.IsZero() {
		c.retransmitAt = now.Add(c.rto)
	}
}

func (c *Conn) windowOpen() bool {
	if c.version == version3 {
		return c.nextOrder < c.oldestPacket()+uint64(c.remoteWindow)
	}
	return c.nextSeq < c.oldestSource()+uint64(c.remoteWindow)
}

func (c *Conn) deliver(seq uint64, payload []byte) {
	if seq < c.nextDelivery {
		return
	}
	packet, queued := c.reorder[seq]
	if len(payload) == 0 {
		if len(packet) > 0 {
			_ = buf.Put(packet)
		}
		packet = nil
	} else {
		if cap(packet) < len(payload) {
			if len(packet) > 0 {
				_ = buf.Put(packet)
			}
			packet = buf.Get(len(payload))
		}
		packet = packet[:len(payload)]
		copy(packet, payload)
	}
	if seq != c.nextDelivery {
		c.reorder[seq] = packet
		return
	}
	if queued {
		delete(c.reorder, seq)
	}
	delivered := false
	for {
		c.nextDelivery = c.following(c.nextDelivery)
		if len(packet) > 0 {
			if c.readHead > 0 && len(c.readQueue) == cap(c.readQueue) {
				c.readQueue = slices.Delete(c.readQueue, 0, c.readHead)
				c.readHead = 0
			}
			c.readQueue = append(c.readQueue, packet)
			delivered = true
		}
		var found bool
		packet, found = c.reorder[c.nextDelivery]
		if !found {
			break
		}
		delete(c.reorder, c.nextDelivery)
	}
	if delivered {
		c.readable.Broadcast()
	}
}

func (c *Conn) following(seq uint64) uint64 {
	seq++
	if c.version == version3 && uint16(seq) == 0 {
		seq++
	}
	return seq
}

func (c *Conn) sample(rtt time.Duration) {
	c.latestRTT = rtt
	if c.srtt == 0 {
		c.srtt = rtt
		c.rttvar = rtt / 2
	} else {
		c.rttvar = (3*c.rttvar + (c.srtt - rtt).Abs()) / 4
		c.srtt = (7*c.srtt + rtt) / 8
	}
	c.rto = min(max(c.srtt+4*c.rttvar, c.floorRTO), maximumRTO)
}

func (c *Conn) ackDelay() time.Duration {
	if c.ackTimeout > 0 {
		return c.ackTimeout
	}
	return min(max(c.srtt/2, ackDelayMinimum), ackDelayMaximum)
}

func (c *Conn) expire() {
	c.access.Lock()
	if c.err != nil {
		c.access.Unlock()
		return
	}
	now := time.Now()
	if !now.Before(c.idleAt) {
		c.fail(E.New("rdpeudp: no packets received for ", idleTimeout))
		c.access.Unlock()
		return
	}
	c.txBuffered = true
	if !c.lossAt.IsZero() && !now.Before(c.lossAt) {
		c.lossAt = time.Time{}
		c.detectLoss(now)
	}
	if !c.retransmitAt.IsZero() && !now.Before(c.retransmitAt) {
		c.retransmitAt = time.Time{}
		oldRTO := c.rto
		c.rto = min(2*c.rto, maximumRTO)
		if !c.connected {
			if c.handshakeRetries >= handshakeRetries {
				c.fail(E.New("rdpeudp: the server did not answer the handshake"))
				c.txBuffered = false
				c.access.Unlock()
				return
			}
			c.handshakeRetries++
			c.write(c.handshake)
			c.retransmitAt = now.Add(c.rto)
		} else {
			if len(c.inflight) > 0 {
				expired := 1
				for expired < len(c.inflight) && now.Sub(c.inflight[expired].sent) >= oldRTO {
					expired++
				}
				c.declareLost(expired)
			}
			if len(c.lost) > 0 {
				c.ptoProbes = max(c.ptoProbes, 2)
			}
			c.updateRetransmit(now)
		}
	}
	c.flush(now)
	c.arm(now)
	c.txBuffered = false
	closed := c.err != nil
	hasTx := len(c.txLens) > 0
	c.access.Unlock()
	if hasTx && !closed {
		c.drainWrites()
	}
}

func (c *Conn) arm(now time.Time) {
	if c.err != nil {
		return
	}
	deadline := c.idleAt
	for _, at := range []time.Time{c.retransmitAt, c.lossAt, c.keepAliveAt} {
		if !at.IsZero() && at.Before(deadline) {
			deadline = at
		}
	}
	if c.unacknowledged > 0 && c.ackAt.Before(deadline) {
		deadline = c.ackAt
	}
	c.timer.Reset(max(deadline.Sub(now), 0))
}

func (c *Conn) flush(now time.Time) {
	if c.err != nil || !c.connected {
		return
	}
	queued := c.queued
	for c.inflightBytes < c.congestionWindow || (c.ptoProbes > 0 && len(c.lost) > 0) {
		var p *outgoing
		if len(c.lost) > 0 {
			overWindow := c.inflightBytes >= c.congestionWindow
			p = c.lost[0]
			c.lost[0] = nil
			c.lost = c.lost[1:]
			if len(c.lost) == 0 {
				c.lost = nil
			}
			if overWindow {
				c.ptoProbes--
			}
			c.retransmits++
			c.retransmitAt = now.Add(c.rto)
		} else if c.inflightBytes < c.congestionWindow && c.queueHead < len(c.queue) && c.windowOpen() {
			p = &outgoing{seq: c.nextSeq, data: c.queue[c.queueHead]}
			c.queue[c.queueHead] = nil
			c.queueHead++
			if c.queueHead == len(c.queue) {
				c.queueHead = 0
				c.queue = c.queue[:0]
			}
			c.queued -= len(p.data)
			c.nextSeq = c.following(c.nextSeq)
			if c.retransmitAt.IsZero() {
				c.retransmitAt = now.Add(c.rto)
			}
		} else {
			break
		}
		p.transmits++
		p.order = c.nextOrder
		p.sent = now
		c.nextOrder++
		c.inflight = append(c.inflight, p)
		c.inflightBytes += len(p.data)
		c.send(p, now)
	}
	if c.queued < queued {
		c.writable.Broadcast()
	}
	if len(c.lost) == 0 {
		c.ptoProbes = 0
	}
	if c.ackNow || c.unacknowledged >= c.ackEvery || c.unacknowledged > 0 && !now.Before(c.ackAt) || !now.Before(c.keepAliveAt) {
		c.send(nil, now)
	}
}

func (c *Conn) send(p *outgoing, now time.Time) {
	if c.version == version3 {
		c.sendPacket(p, now)
	} else {
		c.sendDatagram(p, now)
	}
	c.sentPackets++
	c.keepAliveAt = now.Add(keepAlive)
	c.unacknowledged = 0
	c.ackNow = false
	c.ackAt = time.Time{}
}

func reconstruct(wire uint64, bits uint, reference uint64) uint64 {
	space := uint64(1) << bits
	candidate := reference&^(space-1) | wire
	switch {
	case candidate > reference && candidate-reference > space/2 && candidate >= space:
		return candidate - space
	case candidate < reference && reference-candidate > space/2:
		return candidate + space
	}
	return candidate
}

type reader struct {
	data  []byte
	order binary.ByteOrder
	short bool
}

func (r *reader) take(n int) []byte {
	if r.short || n > len(r.data) {
		r.short = true
		return nil
	}
	b := r.data[:n]
	r.data = r.data[n:]
	return b
}

func (r *reader) u8() byte {
	b := r.take(1)
	if b == nil {
		return 0
	}
	return b[0]
}

func (r *reader) u16() uint16 {
	b := r.take(2)
	if b == nil {
		return 0
	}
	return r.order.Uint16(b)
}

func (r *reader) u32() uint32 {
	b := r.take(4)
	if b == nil {
		return 0
	}
	return r.order.Uint32(b)
}

func (r *reader) rest() []byte {
	b := r.data
	r.data = nil
	return b
}
