package relay

import (
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	numRelayLegs                   = 3
	defaultPartialFlushAge         = 4 * time.Millisecond
	DefaultNormalStalenessFlush    = 250 * time.Millisecond
	DefaultCongestedStalenessFlush = 180 * time.Millisecond
	defaultPingInterval            = 20 * time.Millisecond
	defaultTelemetryInterval       = 40 * time.Millisecond
	defaultFECDecodeGrace          = 1 * time.Millisecond
	defaultAudioDupDelay           = 10 * time.Millisecond
	delayedQueueCapacity           = 32
	emsgsizeStepBytes              = 64
	emsgsizeFloorPayload           = MinTunnelMaxPayloadSize
	pmtudMinProbeInterval          = 300 * time.Millisecond
	pmtudMaxProbeInterval          = 500 * time.Millisecond
	pmtudMissesBeforeShrink        = 2
	pmtudSmallPongsBeforeMiss      = 3
	rtxBudgetWindow                = 10 * time.Millisecond
	rtxBudgetMaxPkts               = 32
	rtxBudgetMaxBytes              = 40 * 1024 // 40 KiB per 10ms window (~32 Mbps RTX cap)
	activeGapTickInterval          = 2 * time.Millisecond
	minTimerDelay                  = 500 * time.Microsecond
	DefaultMaxActiveFECGroups      = 128
	defaultRxFECGroupTTL           = 250 * time.Millisecond
	maxReassemblyMsgs              = 256
	defaultReassemblyTTL           = 250 * time.Millisecond
	ingressErrWarnInterval         = 5 * time.Second
	DefaultDeliveryQueueSize       = 2048
	udpSocketBufferBytes           = 2 << 20 // 2 MiB
	recoveryLatencyRingSize        = 1024
)

// DeliveryMeta describes how a payload was delivered to the upper SRTP/SRTCP layer.
type DeliveryMeta struct {
	Method          DeliveryMethod
	RecoveryLatency time.Duration
	FrameEnd        bool
	IsRTCP          bool
	Recovered       bool
	// CleanForRCTL is true ONLY for non-recovered original packets so Apple's
	// OWRD estimator is never poisoned by FEC or RTX recovery delays.
	CleanForRCTL bool
}

// DeliverFunc receives opaque SRTP/SRTCP payloads along with full sequence and recovery metadata.
type DeliverFunc func(legID LegID, seq uint32, payload []byte, meta DeliveryMeta)

// SimpleDeliverFunc is the non-blocking receiver delivery callback providing
// leg identity, raw opaque payload, recovery status, and RTCP classification.
type SimpleDeliverFunc func(leg LegID, payload []byte, recovered bool, isRTCP bool)

// UplinkFunc receives authenticated, deduplicated uplink payloads (SRTCP RR/FIR/RCTL/LTR
// or uplink mic audio) arriving at SenderRelay from ReceiverRelay.
type UplinkFunc func(leg LegID, payload []byte, isRTCP bool, isFIR bool)

// peerBinding enforces strict UDP peer validation and one-shot peer learning.
type peerBinding struct {
	addr      *net.UDPAddr
	addrPort  netip.AddrPort
	allowedIP netip.Addr
	learned   bool
}

type peerGuard struct {
	mu              sync.Mutex
	cur             atomic.Pointer[peerBinding]
	allowIPFallback bool
}

func newPeerGuard(initialAddr *net.UDPAddr, allowedIP net.IP) *peerGuard {
	return newPeerGuardWithFallback(initialAddr, allowedIP, false)
}

func newPeerGuardWithFallback(initialAddr *net.UDPAddr, allowedIP net.IP, allowIPFallback bool) *peerGuard {
	g := &peerGuard{allowIPFallback: allowIPFallback}
	g.rebind(initialAddr, allowedIP)
	return g
}

func (g *peerGuard) rebind(addr *net.UDPAddr, allowedIP net.IP) {
	g.mu.Lock()
	defer g.mu.Unlock()

	var b peerBinding
	if addr != nil {
		ip, ok := unmapIP(addr.IP)
		if ok {
			b.allowedIP = ip
		}
		if addr.Port != 0 {
			b.addr = cloneUDPAddr(addr)
			if ok {
				apIP := ip
				if addr.Zone != "" && apIP.Is6() {
					apIP = apIP.WithZone(addr.Zone)
				}
				b.addrPort = netip.AddrPortFrom(apIP, uint16(addr.Port))
			}
			b.learned = true
		}
	}
	if !b.allowedIP.IsValid() && len(allowedIP) > 0 {
		if ip, ok := unmapIP(allowedIP); ok {
			b.allowedIP = ip
		}
	}
	if b.addr != nil || b.allowedIP.IsValid() {
		g.cur.Store(&b)
	} else {
		g.cur.Store(nil)
	}
}

func (g *peerGuard) addr() *net.UDPAddr {
	b := g.cur.Load()
	if b == nil {
		return nil
	}
	return b.addr
}

func (g *peerGuard) addrPort() (netip.AddrPort, bool) {
	b := g.cur.Load()
	if b == nil || !b.addrPort.IsValid() {
		return netip.AddrPort{}, false
	}
	return b.addrPort, true
}

// validateAndLearnAddrPort verifies from against the configured/learned peer IP
// (and port once bound/learned) with zero heap allocations. If no peer address
// has been locked yet, it learns from ONCE (strictly after caller has already
// validated Magic, Version, and SessionID).
func (g *peerGuard) validateAndLearnAddrPort(from netip.AddrPort) (netip.AddrPort, bool) {
	if !from.IsValid() {
		return netip.AddrPort{}, false
	}
	fromAddr := from.Addr().Unmap()
	fromIP := fromAddr.WithZone("")
	fromPort := from.Port()

	// Fast lock-free path once peer is configured or already learned.
	if b := g.cur.Load(); b != nil && b.learned && b.addrPort.IsValid() {
		if b.allowedIP.IsValid() && fromIP != b.allowedIP {
			return netip.AddrPort{}, false
		}
		if b.addrPort.Port() != 0 && fromPort != b.addrPort.Port() {
			return netip.AddrPort{}, false
		}
		return b.addrPort, true
	}

	// Slow path: one-shot peer learning guarded by mutex.
	g.mu.Lock()
	defer g.mu.Unlock()

	b := g.cur.Load()
	if b != nil && b.learned && b.addrPort.IsValid() {
		if b.allowedIP.IsValid() && fromIP != b.allowedIP {
			return netip.AddrPort{}, false
		}
		if b.addrPort.Port() != 0 && fromPort != b.addrPort.Port() {
			return netip.AddrPort{}, false
		}
		return b.addrPort, true
	}
	if b != nil && b.allowedIP.IsValid() && fromIP != b.allowedIP && !g.allowIPFallback {
		return netip.AddrPort{}, false
	}
	ap := netip.AddrPortFrom(fromAddr, fromPort)
	learned := &peerBinding{
		addr:      net.UDPAddrFromAddrPort(ap),
		addrPort:  ap,
		allowedIP: fromIP,
		learned:   true,
	}
	g.cur.Store(learned)
	return learned.addrPort, true
}

// validateRawAddrPort enforces AllowedPeerIP / configured RemoteAddr in ModeRaw.
func (g *peerGuard) validateRawAddrPort(from netip.AddrPort) bool {
	b := g.cur.Load()
	if b == nil || !b.allowedIP.IsValid() {
		return true
	}
	if !from.IsValid() {
		return false
	}
	fromIP := from.Addr().Unmap().WithZone("")
	if fromIP != b.allowedIP {
		return false
	}
	if b.addrPort.IsValid() && b.addrPort.Port() != 0 && from.Port() != b.addrPort.Port() {
		return false
	}
	return true
}

func unmapIP(ip net.IP) (netip.Addr, bool) {
	if len(ip) == 0 {
		return netip.Addr{}, false
	}
	a, ok := netip.AddrFromSlice(ip)
	if !ok {
		return netip.Addr{}, false
	}
	return a.Unmap(), true
}

func resolveMaxPayloadSize(configured int) (int, error) {
	if configured == 0 {
		return DefaultTunnelMaxPayloadSize, nil
	}
	if configured < MinTunnelMaxPayloadSize {
		return 0, fmt.Errorf("%w: MaxPayloadSize %d < minimum %d", ErrInvalidConfig, configured, MinTunnelMaxPayloadSize)
	}
	if configured > MaxPayloadSize {
		return 0, fmt.Errorf("%w: configured MaxPayloadSize %d exceeds hard ceiling %d", ErrPayloadTooLarge, configured, MaxPayloadSize)
	}
	return configured, nil
}

// SenderConfig configures SenderRelay.
type SenderConfig struct {
	SessionID         uint32
	Mode              RelayMode
	ListenAddr        string // Local UDP bind address (default "127.0.0.1:0")
	Conn              *net.UDPConn
	KeepConnOpen      bool // If true with Conn != nil, Close() leaves Conn open for reuse
	RemoteAddr             *net.UDPAddr
	AllowedPeerIP          net.IP // Optional peer IP fence before one-shot UDP port learning
	AllowNATPeerIPFallback bool   // When RemoteAddr==nil (NAT), permit one-shot learning on authenticated SessionID even if TCP/UDP egress IPs differ (CGNAT/Surge split)
	MaxPayloadSize         int    // Default 1180B (fits 1280B IPv6/Tailscale/5G MTU); hard ceiling 1440B
	NominalK          int    // Default 8
	MaxM              int    // Default 4
	PartialFlushDelay time.Duration
	// StalenessFlushThreshold overrides the frame-boundary staleness guard
	// (default 180ms when congested, 250ms normal).
	StalenessFlushThreshold time.Duration
	PingInterval            time.Duration
	// AudioDupOnLoss enables low-latency 1+1 duplication for LegAudio under physical loss
	// (default true in ModePhase2FECRTX; bypasses video FEC batching & congestion throttling).
	AudioDupOnLoss *bool
	// AudioDupAlways unconditionally sends 1+1 duplicates on LegAudio in ModePhase2FECRTX.
	AudioDupAlways bool
	// OnUplink is invoked when an authenticated, deduplicated uplink packet arrives from ReceiverRelay.
	OnUplink   func(leg LegID, payload []byte, isRTCP bool, isFIR bool)
	RTXConfig  RTXBufferConfig
	RCTLConfig RCTLConfig
}

// SenderMetrics summarizes SenderRelay counters and dual-layer RCTL status.
type SenderMetrics struct {
	Sent              uint64
	FragmentedSent    uint64 // Ingress datagrams > MaxPayloadSize split into relay fragments
	OversizeDrops     uint64 // Ingress datagrams > MaxIngressDatagramSize dropped
	ParitySent        uint64
	RTXSent           uint64
	AudioDupSent      uint64
	NACKsReceived     uint64
	TelemetryReceived uint64
	UplinkReceived    uint64
	UplinkDupBlocked  uint64
	FIRCancellations  uint64
	StalenessFlushes  uint64
	RejectedPackets   uint64
	PayloadBytesSent  uint64
	WireBytesSent     uint64
	OverheadPct       float64
	CurrentM          int
	PeakM             int
	CongestionEvents  uint64
	RCTL              RCTLSnapshot
}

type senderLeg struct {
	mu              sync.Mutex
	legID           LegID
	nextSeq         uint32
	groupID         uint16
	groupBaseSeq    uint32
	groupOpenedAt   time.Time
	groupOpenedNS   atomic.Int64
	groupLen        atomic.Int32
	groupBuf        [][]byte
	groupSlab       [MaxDataShards][MaxPayloadSize]byte
	paritySlab      [MaxParityShards * (2 + MaxPayloadSize)]byte
	paritySlices    [MaxParityShards][]byte
	groupFragmented bool
	nextFragMsgID   uint16
	frameStartedAt  time.Time
	lastFrameEndAt  time.Time
	atFrameBoundary bool
	rtxBuf          *RTXBuffer
	uplinkDedup     *DedupWindow

	localMu        sync.RWMutex
	localConn      *net.UDPConn
	localTargetAP  netip.AddrPort
	hasLocalTarget atomic.Bool
}

func (l *senderLeg) clearGroupLocked() {
	l.groupBuf = l.groupBuf[:0]
	l.groupFragmented = false
	l.groupLen.Store(0)
	l.groupOpenedNS.Store(0)
	l.groupID++
}

func udpAddrToAddrPort(addr *net.UDPAddr) netip.AddrPort {
	if addr == nil || addr.Port == 0 {
		return netip.AddrPort{}
	}
	ip, ok := unmapIP(addr.IP)
	if !ok {
		return netip.AddrPort{}
	}
	if addr.Zone != "" && ip.Is6() {
		ip = ip.WithZone(addr.Zone)
	}
	return netip.AddrPortFrom(ip, uint16(addr.Port))
}

func (l *senderLeg) setLocalSocket(conn *net.UDPConn, target *net.UDPAddr) {
	ap := udpAddrToAddrPort(target)
	l.localMu.Lock()
	l.localConn = conn
	l.localTargetAP = ap
	l.hasLocalTarget.Store(ap.IsValid())
	l.localMu.Unlock()
}

func (l *senderLeg) learnLocalTargetIfUnsetAddrPort(from netip.AddrPort) {
	if !from.IsValid() || l.hasLocalTarget.Load() {
		return
	}
	ap := netip.AddrPortFrom(from.Addr().Unmap(), from.Port())
	l.localMu.Lock()
	if !l.localTargetAP.IsValid() {
		l.localTargetAP = ap
		l.hasLocalTarget.Store(true)
	}
	l.localMu.Unlock()
}

func (l *senderLeg) writeLocalUplink(payload []byte) {
	l.localMu.RLock()
	conn := l.localConn
	target := l.localTargetAP
	l.localMu.RUnlock()
	if conn == nil {
		return
	}
	if conn.RemoteAddr() != nil {
		_, _ = conn.Write(payload)
		return
	}
	if target.IsValid() {
		_, _ = conn.WriteToUDPAddrPort(payload, target)
	}
}

func (l *senderLeg) clearLocalSocket() {
	l.localMu.Lock()
	l.localConn = nil
	l.localTargetAP = netip.AddrPort{}
	l.hasLocalTarget.Store(false)
	l.localMu.Unlock()
}

type delayedWireEntry struct {
	sendAt  time.Time
	remote  netip.AddrPort
	wireLen uint16
	wire    [ParityHeaderSize + 2 + MaxPayloadSize]byte
}

// delayedWireQueue is a fixed-capacity ring queue ordered by sendAt used for
// staggered 10ms audio 1+1 duplicates and multi-shard FEC parity smoothing.
type delayedWireQueue struct {
	mu      sync.Mutex
	entries [delayedQueueCapacity]delayedWireEntry
	head    int
	count   int
	nextDue atomic.Int64 // UnixNano of earliest entry, or 0 when empty
}

func (q *delayedWireQueue) enqueue(wire []byte, remote netip.AddrPort, sendAt time.Time) bool {
	if len(wire) == 0 || len(wire) > len(q.entries[0].wire) {
		return false
	}
	q.mu.Lock()
	prevDue := q.nextDue.Load()
	if q.count == delayedQueueCapacity {
		q.head = (q.head + 1) % delayedQueueCapacity
		q.count--
	}
	pos := q.count
	q.count++
	for pos > 0 {
		curIdx := (q.head + pos) % delayedQueueCapacity
		prevIdx := (q.head + pos - 1) % delayedQueueCapacity
		if !sendAt.Before(q.entries[prevIdx].sendAt) {
			break
		}
		q.entries[curIdx] = q.entries[prevIdx]
		pos--
	}
	dst := &q.entries[(q.head+pos)%delayedQueueCapacity]
	dst.sendAt = sendAt
	dst.remote = remote
	dst.wireLen = uint16(len(wire))
	copy(dst.wire[:len(wire)], wire)
	headDue := q.entries[q.head].sendAt.UnixNano()
	q.nextDue.Store(headDue)
	q.mu.Unlock()
	return prevDue == 0 || headDue < prevDue
}

func (q *delayedWireQueue) popDue(now time.Time, dst []byte) ([]byte, netip.AddrPort, bool) {
	dueNS := q.nextDue.Load()
	if dueNS == 0 || now.UnixNano() < dueNS {
		return nil, netip.AddrPort{}, false
	}
	q.mu.Lock()
	if q.count == 0 || now.Before(q.entries[q.head].sendAt) {
		q.mu.Unlock()
		return nil, netip.AddrPort{}, false
	}
	e := &q.entries[q.head]
	n := int(e.wireLen)
	out := append(dst[:0], e.wire[:n]...)
	remote := e.remote
	q.head = (q.head + 1) % delayedQueueCapacity
	q.count--
	if q.count == 0 {
		q.nextDue.Store(0)
	} else {
		q.nextDue.Store(q.entries[q.head].sendAt.UnixNano())
	}
	q.mu.Unlock()
	return out, remote, true
}

func (q *delayedWireQueue) nextDueNS() int64 {
	return q.nextDue.Load()
}

// rtxRateLimiter enforces a per-10ms packet and byte budget on SenderRelay RTX
// responses so large NACK storms cannot starve recvLoop or overflow shallow queues.
type rtxRateLimiter struct {
	windowStart time.Time
	pktsSent    int
	bytesSent   int
}

func (l *rtxRateLimiter) allow(now time.Time) bool {
	if l.windowStart.IsZero() || now.Sub(l.windowStart) >= rtxBudgetWindow {
		l.windowStart = now
		l.pktsSent = 0
		l.bytesSent = 0
	}
	return l.pktsSent < rtxBudgetMaxPkts && l.bytesSent < rtxBudgetMaxBytes
}

func (l *rtxRateLimiter) record(now time.Time, wireBytes int) {
	if l.windowStart.IsZero() || now.Sub(l.windowStart) >= rtxBudgetWindow {
		l.windowStart = now
		l.pktsSent = 0
		l.bytesSent = 0
	}
	l.pktsSent++
	l.bytesSent += wireBytes
}

// SenderRelay implements the Mac-side transparent UDP FEC/RTX relay sender
// with bidirectional uplink forwarding back into ScreensharingAgent's local UDP legs.
type SenderRelay struct {
	cfg                 SenderConfig
	maxPayloadSize      int
	effectiveMaxPayload atomic.Int32
	audioDupOnLoss      bool
	audioDupDelay       time.Duration
	conn                *net.UDPConn
	peer                *peerGuard
	codec               *RSCodec
	rctl                *DualLayerRCTL
	legs                [numRelayLegs]*senderLeg
	audioDupQueue       delayedWireQueue
	parityPaceQueue     delayedWireQueue

	sent              atomic.Uint64
	fragmentedSent    atomic.Uint64
	oversizeDrops     atomic.Uint64
	paritySent        atomic.Uint64
	rtxSent           atomic.Uint64
	rtxBudgetDrops    atomic.Uint64
	audioDupSent      atomic.Uint64
	nacksReceived     atomic.Uint64
	telemetryReceived atomic.Uint64
	uplinkReceived    atomic.Uint64
	uplinkDupBlocked  atomic.Uint64
	firCancellations  atomic.Uint64
	stalenessFlushes  atomic.Uint64
	rejectedPackets   atomic.Uint64
	payloadBytesSent  atomic.Uint64
	wireBytesSent     atomic.Uint64
	pingSeq           atomic.Uint32
	lastIngressErrNS  atomic.Int64
	tickWakeups       atomic.Uint64

	// lifecycleMu guards closed + ingressConns registration + wg.Add(1) so
	// StartIngressUDP / AttachLocalLegUDP never race with Close().
	lifecycleMu  sync.Mutex
	ingressConns []*net.UDPConn

	// writeToRemoteHook is an optional test hook overriding s.conn.WriteToUDPAddrPort.
	writeToRemoteHook atomic.Pointer[func([]byte, netip.AddrPort) (int, error)]

	// RFC 8899 DPLPMTUD state for detecting silent downstream MTU blackholes
	// (e.g. home router SNAT or nested VPN/5G tunnels with MTU < local NIC MTU).
	// Uses wire-compatible padded TypeControlPing probes (ReceiverRelay parses
	// the first 16B and echoes ProbeSeq back in TypeControlPong).
	pmtudMu              sync.Mutex
	pmtudConfirmed       int
	pmtudPendingSeq      uint32
	pmtudPendingSize     int
	pmtudPendingSentAt   time.Time
	pmtudSmallPongs      int
	pmtudConsecutiveMiss int
	pmtudLastProbeAt     time.Time

	tickWakeCh chan struct{}
	stopCh     chan struct{}
	closed     atomic.Bool
	wg         sync.WaitGroup
}

func (s *SenderRelay) wakeTick() {
	select {
	case s.tickWakeCh <- struct{}{}:
	default:
	}
}

func (s *SenderRelay) resetPMTUD() {
	s.pmtudMu.Lock()
	s.pmtudConfirmed = 0
	s.pmtudPendingSeq = 0
	s.pmtudPendingSize = 0
	s.pmtudPendingSentAt = time.Time{}
	s.pmtudSmallPongs = 0
	s.pmtudConsecutiveMiss = 0
	s.pmtudLastProbeAt = time.Time{}
	s.pmtudMu.Unlock()
}

var pmtudPayloadLadder = [...]int{1180, 1080, 960, 840, 720, MinTunnelMaxPayloadSize}

func nextLowerPMTUDPayload(cur int) int {
	for _, step := range pmtudPayloadLadder {
		if step < cur {
			return step
		}
	}
	return MinTunnelMaxPayloadSize
}

func (s *SenderRelay) stepDownEffectivePayload(next int) bool {
	if next < MinTunnelMaxPayloadSize {
		next = MinTunnelMaxPayloadSize
	}
	for {
		cur := int(s.effectiveMaxPayload.Load())
		if cur <= next {
			return false
		}
		if s.effectiveMaxPayload.CompareAndSwap(int32(cur), int32(next)) {
			// Drop any open partial FEC groups built at the oversized MTU so
			// subsequent video shards and parity fit the reduced payload ceiling.
			for _, leg := range s.legs {
				if leg == nil || leg.legID == LegAudio || leg.groupLen.Load() == 0 {
					continue
				}
				leg.mu.Lock()
				if len(leg.groupBuf) > 0 {
					leg.clearGroupLocked()
				}
				leg.mu.Unlock()
			}
			return true
		}
	}
}

func (s *SenderRelay) handleEMSGSIZE(err error) bool {
	if !errors.Is(err, syscall.EMSGSIZE) {
		return false
	}
	floor := emsgsizeFloorPayload
	if s.maxPayloadSize < floor {
		floor = MinTunnelMaxPayloadSize
	}
	for {
		cur := int(s.effectiveMaxPayload.Load())
		if cur <= floor {
			return true
		}
		next := cur - emsgsizeStepBytes
		if next < floor {
			next = floor
		}
		if s.effectiveMaxPayload.CompareAndSwap(int32(cur), int32(next)) {
			return true
		}
	}
}

func (s *SenderRelay) setWriteToRemoteHook(fn func([]byte, netip.AddrPort) (int, error)) {
	if fn == nil {
		s.writeToRemoteHook.Store(nil)
		return
	}
	s.writeToRemoteHook.Store(&fn)
}

func (s *SenderRelay) writeToRemote(wire []byte, remote netip.AddrPort) (int, error) {
	if fn := s.writeToRemoteHook.Load(); fn != nil {
		return (*fn)(wire, remote)
	}
	return s.conn.WriteToUDPAddrPort(wire, remote)
}

// NewSenderRelay binds (or adopts) a UDP socket and starts the background
// reverse-channel (NACK/Pong/Telemetry/Uplink) and partial-group flush loops.
func NewSenderRelay(cfg SenderConfig) (*SenderRelay, error) {
	if cfg.Mode != ModeRaw && cfg.SessionID == 0 {
		return nil, ErrInvalidSessionID
	}
	maxPayload, err := resolveMaxPayloadSize(cfg.MaxPayloadSize)
	if err != nil {
		return nil, err
	}
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = "127.0.0.1:0"
	}
	if cfg.NominalK <= 0 || cfg.NominalK > MaxDataShards {
		cfg.NominalK = 8
	}
	if cfg.MaxM <= 0 || cfg.MaxM > MaxParityShards {
		cfg.MaxM = 4
	}
	if cfg.PartialFlushDelay <= 0 {
		cfg.PartialFlushDelay = defaultPartialFlushAge
	}
	if cfg.PingInterval <= 0 {
		cfg.PingInterval = defaultPingInterval
	}
	audioDupOnLoss := true
	if cfg.AudioDupOnLoss != nil {
		audioDupOnLoss = *cfg.AudioDupOnLoss
	}

	cfg.RCTLConfig.NominalK = cfg.NominalK
	cfg.RCTLConfig.MaxM = cfg.MaxM
	cfg.RCTLConfig.DisableFEC = cfg.Mode != ModePhase2FECRTX

	conn := cfg.Conn
	if conn == nil {
		laddr, err := net.ResolveUDPAddr("udp", cfg.ListenAddr)
		if err != nil {
			return nil, err
		}
		conn, err = net.ListenUDP("udp", laddr)
		if err != nil {
			return nil, err
		}
		_ = conn.SetReadBuffer(udpSocketBufferBytes)
		_ = conn.SetWriteBuffer(udpSocketBufferBytes)
	} else {
		_ = conn.SetReadDeadline(time.Time{})
	}

	s := &SenderRelay{
		cfg:            cfg,
		maxPayloadSize: maxPayload,
		audioDupOnLoss: audioDupOnLoss,
		audioDupDelay:  defaultAudioDupDelay,
		conn:           conn,
		peer:           newPeerGuardWithFallback(cfg.RemoteAddr, cfg.AllowedPeerIP, cfg.AllowNATPeerIPFallback),
		codec:          NewRSCodec(),
		rctl:           NewDualLayerRCTL(cfg.RCTLConfig),
		tickWakeCh:     make(chan struct{}, 1),
		stopCh:         make(chan struct{}),
	}
	s.effectiveMaxPayload.Store(int32(maxPayload))
	for i := 0; i < numRelayLegs; i++ {
		rtxCfg := cfg.RTXConfig
		if LegID(i) == LegAudio && rtxCfg.Capacity == 0 {
			rtxCfg.Capacity = 512
		}
		s.legs[i] = &senderLeg{
			legID:       LegID(i),
			nextSeq:     1,
			groupBuf:    make([][]byte, 0, cfg.NominalK),
			rtxBuf:      NewRTXBuffer(rtxCfg),
			uplinkDedup: NewDedupWindow(),
		}
	}

	s.wg.Add(2)
	go s.recvLoop()
	go s.tickLoop()
	return s, nil
}

// LocalAddr returns the local UDP address of the outer tunnel socket.
func (s *SenderRelay) LocalAddr() *net.UDPAddr {
	return s.conn.LocalAddr().(*net.UDPAddr)
}

// MaxPayloadSize returns the active per-tunnel path-MTU payload ceiling
// (reflecting any automatic EMSGSIZE downshift).
func (s *SenderRelay) MaxPayloadSize() int {
	return int(s.effectiveMaxPayload.Load())
}

// RebindPeer updates the authenticated destination UDP peer address (e.g. after
// an authenticated control-channel rebind).
func (s *SenderRelay) RebindPeer(addr *net.UDPAddr) {
	if addr != nil {
		s.peer.rebind(addr, addr.IP)
		s.resetPMTUD()
		s.wakeTick()
	}
}

// SetRemoteAddr updates the destination UDP address of the outer tunnel.
func (s *SenderRelay) SetRemoteAddr(addr *net.UDPAddr) {
	s.RebindPeer(addr)
}

// RCTL returns the sender's DualLayerRCTL instance for inspection or testing.
func (s *SenderRelay) RCTL() *DualLayerRCTL {
	return s.rctl
}

// AttachLocalLegUDP attaches an already-bound local UDP socket (such as
// <en0_ip>:P paired with ScreensharingAgent's 127.0.0.1:P) to legID for
// bidirectional forwarding:
//   - Incoming datagrams on conn -> SendPacket(legID, payload, isRTCP, frameEnd)
//   - Uplink packets from ReceiverRelay for legID -> written directly to conn/targetAddr.
//
// SenderRelay takes ownership of conn and closes it cleanly on Close().
func (s *SenderRelay) AttachLocalLegUDP(legID LegID, conn *net.UDPConn, targetAddr *net.UDPAddr) error {
	if int(legID) >= numRelayLegs {
		return fmt.Errorf("relay: invalid legID %d", legID)
	}
	if conn == nil {
		return errors.New("relay: nil local leg UDP connection")
	}

	// Guard closed check + socket registration + wg.Add(1) under the SAME mutex
	// so Close() can never race with startup or leak sockets.
	s.lifecycleMu.Lock()
	if s.closed.Load() {
		s.lifecycleMu.Unlock()
		return net.ErrClosed
	}
	s.ingressConns = append(s.ingressConns, conn)
	leg := s.legs[legID]
	leg.setLocalSocket(conn, targetAddr)
	s.wg.Add(1)
	s.lifecycleMu.Unlock()

	go func() {
		defer s.wg.Done()
		buf := make([]byte, MaxIngressDatagramSize)
		for {
			n, from, err := conn.ReadFromUDPAddrPort(buf)
			if err != nil {
				if s.closed.Load() || errors.Is(err, net.ErrClosed) {
					return
				}
				continue
			}
			if n == 0 {
				continue
			}
			leg.learnLocalTargetIfUnsetAddrPort(from)
			pkt := buf[:n]
			isRTCP := IsRTCPPayload(pkt)
			// Detect RTP Marker bit (byte 1, bit 7) as an advisory frame boundary
			// on non-RTCP packets without mutating any payload byte.
			frameEnd := !isRTCP && n >= 12 && (pkt[0]>>6) == 2 && (pkt[1]&0x80) != 0
			if err := s.SendPacket(legID, pkt, isRTCP, frameEnd); err != nil && !s.closed.Load() {
				nowNS := time.Now().UnixNano()
				prevNS := s.lastIngressErrNS.Load()
				if nowNS-prevNS >= ingressErrWarnInterval.Nanoseconds() && s.lastIngressErrNS.CompareAndSwap(prevNS, nowNS) {
					log.Printf("relay: SendPacket error on leg %s (len=%d): %v", legID, n, err)
				}
			}
		}
	}()
	return nil
}

// StartIngressUDP binds a local UDP socket that transparently forwards any received
// opaque UDP datagrams into the relay under legID and routes uplink packets back.
func (s *SenderRelay) StartIngressUDP(legID LegID, listenAddr string) (*net.UDPAddr, error) {
	if int(legID) >= numRelayLegs {
		return nil, fmt.Errorf("relay: invalid legID %d", legID)
	}
	if s.closed.Load() {
		return nil, net.ErrClosed
	}
	laddr, err := net.ResolveUDPAddr("udp", listenAddr)
	if err != nil {
		return nil, err
	}
	uconn, err := net.ListenUDP("udp", laddr)
	if err != nil {
		return nil, err
	}
	_ = uconn.SetReadBuffer(udpSocketBufferBytes)
	_ = uconn.SetWriteBuffer(udpSocketBufferBytes)

	if err := s.AttachLocalLegUDP(legID, uconn, nil); err != nil {
		_ = uconn.Close()
		return nil, err
	}
	return uconn.LocalAddr().(*net.UDPAddr), nil
}

// Send transmits an opaque media (SRTP) UDP payload over the relay tunnel.
// For explicit RTCP bypass control, use SendPacket.
func (s *SenderRelay) Send(legID LegID, payload []byte, frameEnd bool) error {
	return s.SendPacket(legID, payload, false, frameEnd)
}

// SendPacket transmits an opaque UDP payload over the relay tunnel with zero buffering delay.
//   - When isRTCP == true: bypasses video FEC blocks and forwards immediately with FlagRTCP.
//   - For LegAudio: bypasses video FEC batching and video congestion FEC throttling,
//     and uses low-latency 1+1 duplication when loss is active (or AudioDupAlways is set).
//   - For LegVideo1 / LegVideo2 non-RTCP packets: uses dynamic RS-FEC + RTX.
func (s *SenderRelay) SendPacket(legID LegID, payload []byte, isRTCP bool, frameEnd bool) error {
	return s.sendPacketAt(legID, payload, isRTCP, frameEnd, time.Now())
}

func (s *SenderRelay) stalenessThreshold() time.Duration {
	if s.cfg.StalenessFlushThreshold > 0 {
		return s.cfg.StalenessFlushThreshold
	}
	if s.rctl.CongestionSignal() != CongestionNone {
		return DefaultCongestedStalenessFlush
	}
	return DefaultNormalStalenessFlush
}

func (s *SenderRelay) sendPacketAt(legID LegID, payload []byte, isRTCP bool, frameEnd bool, now time.Time) error {
	if int(legID) >= numRelayLegs {
		return fmt.Errorf("relay: invalid legID %d", legID)
	}
	if len(payload) > MaxIngressDatagramSize {
		s.oversizeDrops.Add(1)
		return fmt.Errorf("%w: %d > %d", ErrPayloadTooLarge, len(payload), MaxIngressDatagramSize)
	}
	remote, ok := s.peer.addrPort()
	if !ok {
		return errors.New("relay: sender remote UDP address not configured")
	}

	if s.cfg.Mode == ModeRaw {
		n, err := s.conn.WriteToUDPAddrPort(payload, remote)
		if err != nil {
			return err
		}
		s.sent.Add(1)
		s.payloadBytesSent.Add(uint64(len(payload)))
		s.wireBytesSent.Add(uint64(n))
		return nil
	}

	leg := s.legs[legID]
	leg.mu.Lock()
	defer leg.mu.Unlock()

	isAudio := legID == LegAudio
	isVideo := !isRTCP && !isAudio

	// Frame-boundary staleness guard for video legs:
	// If an outbound burst/queue stalls past StalenessFlushThreshold (180ms congested /
	// 250ms normal) while positioned at or arriving at a FlagFrameEnd boundary, drop
	// stale queued pre-boundary entries in RTXBuffer and any pending partial FEC group
	// instead of flushing 300ms-old P-frames.
	stalledAtBoundary := false
	if isVideo {
		threshold := s.stalenessThreshold()
		if leg.atFrameBoundary && !leg.lastFrameEndAt.IsZero() && now.Sub(leg.lastFrameEndAt) >= threshold {
			droppedRTX := leg.rtxBuf.DropOlderThan(now, threshold)
			droppedGroup := false
			if len(leg.groupBuf) > 0 && now.Sub(leg.groupOpenedAt) >= threshold {
				leg.clearGroupLocked()
				droppedGroup = true
			}
			if droppedRTX > 0 || droppedGroup {
				s.stalenessFlushes.Add(1)
			}
			leg.atFrameBoundary = false
		}
		if frameEnd {
			frameStalled := !leg.frameStartedAt.IsZero() && now.Sub(leg.frameStartedAt) >= threshold
			groupStalled := len(leg.groupBuf) > 0 && now.Sub(leg.groupOpenedAt) >= threshold
			if frameStalled || groupStalled {
				droppedRTX := leg.rtxBuf.DropOlderThan(now, threshold)
				droppedGroup := false
				if len(leg.groupBuf) > 0 {
					leg.clearGroupLocked()
					droppedGroup = true
				}
				if droppedRTX > 0 || droppedGroup {
					s.stalenessFlushes.Add(1)
				}
				stalledAtBoundary = true
			}
		}
	}

	// Fast path: 100% zero overhead when payload fits inside effectiveMaxPayload.
	effMaxPayload := int(s.effectiveMaxPayload.Load())
	if len(payload) <= effMaxPayload {
		return s.sendSingleShardLocked(leg, legID, payload, isRTCP, frameEnd, false, stalledAtBoundary, remote, now)
	}

	// Transparent relay-level fragmentation path for oversized ingress datagrams
	// (e.g. 1380-1460B LAN or up to 16384B lo0 jumbo UDP packets).
	maxShardData := effMaxPayload - FragmentHeaderSize
	fragCount := (len(payload) + maxShardData - 1) / maxShardData
	if fragCount > 255 {
		s.oversizeDrops.Add(1)
		return fmt.Errorf("%w: %d bytes requires %d fragments (> 255)", ErrPayloadTooLarge, len(payload), fragCount)
	}

	msgID := leg.nextFragMsgID
	leg.nextFragMsgID++

	var shardBuf [MaxPayloadSize]byte
	off := 0
	for idx := 0; idx < fragCount; idx++ {
		// Distribute bytes evenly across fragments (e.g. 1300B -> 650B + 650B instead of
		// 1176B + 124B) so every shard stays well below path MTU and RS-FEC parity avoids
		// zero-padding bloat on short trailing shards.
		rem := len(payload) - off
		chunksLeft := fragCount - idx
		chunk := (rem + chunksLeft - 1) / chunksLeft
		if chunk > maxShardData {
			chunk = maxShardData
		}
		shard := AppendFragmentHeader(shardBuf[:0], msgID, uint8(idx), uint8(fragCount))
		shard = append(shard, payload[off:off+chunk]...)
		off += chunk
		shardFrameEnd := frameEnd && idx == fragCount-1
		if err := s.sendSingleShardLocked(leg, legID, shard, isRTCP, shardFrameEnd, true, stalledAtBoundary, remote, now); err != nil {
			if len(leg.groupBuf) > 0 {
				leg.clearGroupLocked()
			}
			return err
		}
	}
	s.fragmentedSent.Add(1)
	return nil
}

func (s *SenderRelay) sendSingleShardLocked(
	leg *senderLeg,
	legID LegID,
	payload []byte,
	isRTCP bool,
	frameEnd bool,
	isFragmented bool,
	stalledAtBoundary bool,
	remote netip.AddrPort,
	now time.Time,
) error {
	isAudio := legID == LegAudio
	isVideo := !isRTCP && !isAudio
	useVideoFEC := s.cfg.Mode == ModePhase2FECRTX && isVideo

	k := s.cfg.NominalK
	m := 0
	if useVideoFEC && !stalledAtBoundary {
		m = s.rctl.CurrentM()
	}

	// If video FEC transitioned to m == 0 while a partial group was buffered, drop cleanly.
	if isVideo && m == 0 && len(leg.groupBuf) > 0 {
		leg.clearGroupLocked()
	}

	// Keep each RS-FEC group homogeneous (either all fragmented shards or all
	// unfragmented packets) so TypeFECParity's ExtFlagFragmented bit uniquely
	// identifies recovered shards on the receiver without extra wire overhead.
	if m > 0 && len(leg.groupBuf) > 0 && leg.groupFragmented != isFragmented {
		s.flushGroupLocked(leg, m, remote, now)
	}

	seq := leg.nextSeq

	var flags uint8
	if frameEnd && !isRTCP {
		flags |= FlagFrameEnd
	}
	if isRTCP {
		flags |= FlagRTCP
	}
	if m > 0 {
		flags |= FlagFECEnabled
	}
	if s.rctl.CongestionSignal() == CongestionActive {
		flags |= FlagCongestionECN
	}

	var reserved uint8
	if isFragmented {
		reserved |= ExtFlagFragmented
	}

	var fecGroupID uint16
	var fecIdx, fecK, fecM uint8
	if m > 0 {
		fecGroupID = leg.groupID
		fecIdx = uint8(len(leg.groupBuf))
		fecK = uint8(k)
		fecM = uint8(m)
	}

	hdr := Header{
		Magic:      ProtocolMagic,
		Version:    ProtocolVersion,
		Type:       TypeData,
		SessionID:  s.cfg.SessionID,
		LegID:      legID,
		Flags:      flags,
		OuterSeq:   seq,
		FECGroupID: fecGroupID,
		FECIdx:     fecIdx,
		FECK:       fecK,
		FECM:       fecM,
		Reserved:   reserved,
	}

	var wireBuf [HeaderSize + MaxPayloadSize]byte
	wire, err := AppendPacket(wireBuf[:0], hdr, payload)
	if err != nil {
		return err
	}
	n, err := s.writeToRemote(wire, remote)
	if err != nil {
		s.handleEMSGSIZE(err)
		return err
	}
	leg.nextSeq++

	s.sent.Add(1)
	s.payloadBytesSent.Add(uint64(len(payload)))
	s.wireBytesSent.Add(uint64(n))
	s.rctl.OnDataSent()

	leg.rtxBuf.Store(hdr, payload, now)

	// LegAudio staggered 10ms 1+1 duplication (bypasses video FEC batching and video
	// congestion throttling so audio stays protected across 2-10ms wireless loss bursts
	// while the primary packet still ships immediately at 0ms).
	if isAudio && s.shouldDuplicateAudio() {
		dupHdr := hdr
		dupHdr.Flags |= FlagDuplicate
		if dupWire, derr := AppendPacket(wireBuf[:0], dupHdr, payload); derr == nil {
			if s.audioDupDelay <= 0 {
				if dn, werr := s.conn.WriteToUDPAddrPort(dupWire, remote); werr == nil {
					s.audioDupSent.Add(1)
					s.wireBytesSent.Add(uint64(dn))
				} else {
					s.handleEMSGSIZE(werr)
				}
			} else if s.audioDupQueue.enqueue(dupWire, remote, now.Add(s.audioDupDelay)) {
				s.wakeTick()
			}
		}
	}

	if m > 0 {
		slotIdx := len(leg.groupBuf)
		pktCopy := leg.groupSlab[slotIdx][:len(payload)]
		copy(pktCopy, payload)
		if slotIdx == 0 {
			leg.groupBaseSeq = seq
			leg.groupOpenedAt = now
			leg.groupOpenedNS.Store(now.UnixNano())
			leg.groupFragmented = isFragmented
		}
		leg.groupBuf = append(leg.groupBuf, pktCopy)
		leg.groupLen.Store(int32(len(leg.groupBuf)))
		if len(leg.groupBuf) >= k || frameEnd {
			s.flushGroupLocked(leg, m, remote, now)
		} else if slotIdx == 0 {
			s.wakeTick()
		}
	}

	if isVideo {
		if frameEnd {
			leg.atFrameBoundary = true
			leg.lastFrameEndAt = now
			leg.frameStartedAt = time.Time{}
		} else {
			leg.atFrameBoundary = false
			if leg.frameStartedAt.IsZero() {
				leg.frameStartedAt = now
			}
		}
	}
	return nil
}

func (s *SenderRelay) shouldDuplicateAudio() bool {
	if s.cfg.Mode != ModePhase2FECRTX {
		return false
	}
	if s.cfg.AudioDupAlways {
		return true
	}
	if !s.audioDupOnLoss {
		return false
	}
	return s.rctl.HasPhysicalLoss()
}

// FlushAll immediately flushes any open partial FEC groups across video legs.
func (s *SenderRelay) FlushAll() {
	if s.cfg.Mode != ModePhase2FECRTX {
		return
	}
	remote, ok := s.peer.addrPort()
	if !ok {
		return
	}
	now := time.Now()
	for _, leg := range s.legs {
		if leg.legID == LegAudio {
			continue
		}
		leg.mu.Lock()
		if len(leg.groupBuf) > 0 {
			m := s.rctl.CurrentM()
			if m > 0 {
				s.flushGroupLocked(leg, m, remote, now)
			} else {
				leg.clearGroupLocked()
			}
		}
		leg.mu.Unlock()
	}
}

func (s *SenderRelay) flushGroupLocked(leg *senderLeg, nominalM int, remote netip.AddrPort, now time.Time) {
	actualK := len(leg.groupBuf)
	if actualK == 0 || nominalM <= 0 {
		leg.groupBuf = leg.groupBuf[:0]
		leg.groupLen.Store(0)
		leg.groupOpenedNS.Store(0)
		return
	}
	actualM := nominalM
	if actualK < s.cfg.NominalK {
		actualM = (nominalM*actualK + s.cfg.NominalK - 1) / s.cfg.NominalK
		if actualM < 1 {
			actualM = 1
		}
		if actualM > nominalM {
			actualM = nominalM
		}
	}

	parity, maxOrigLen, err := s.codec.EncodeGroupInto(leg.paritySlab[:], leg.paritySlices[:0], leg.groupBuf, actualM)
	if err == nil && len(parity) > 0 {
		var flags uint8 = FlagFECEnabled
		if actualK < s.cfg.NominalK {
			flags |= FlagPartialFlush
		}
		var reserved uint8
		if leg.groupFragmented {
			reserved |= ExtFlagFragmented
		}
		paceExtraShards := len(parity) > 1 && s.rctl.RTT() >= 2*time.Millisecond
		var wireBuf [ParityHeaderSize + 2 + MaxPayloadSize]byte
		for pIdx, shard := range parity {
			hdr := Header{
				Magic:      ProtocolMagic,
				Version:    ProtocolVersion,
				Type:       TypeFECParity,
				SessionID:  s.cfg.SessionID,
				LegID:      leg.legID,
				Flags:      flags,
				OuterSeq:   leg.groupBaseSeq,
				FECGroupID: leg.groupID,
				FECIdx:     uint8(pIdx),
				FECK:       uint8(actualK),
				FECM:       uint8(actualM),
				Reserved:   reserved,
				OrigLen:    uint16(maxOrigLen),
			}
			wire, err := AppendPacket(wireBuf[:0], hdr, shard)
			if err != nil {
				continue
			}
			if pIdx > 0 && paceExtraShards {
				if s.parityPaceQueue.enqueue(wire, remote, now.Add(time.Duration(pIdx)*time.Millisecond)) {
					s.wakeTick()
				}
				continue
			}
			if n, err := s.writeToRemote(wire, remote); err == nil {
				s.paritySent.Add(1)
				s.wireBytesSent.Add(uint64(n))
			} else if s.handleEMSGSIZE(err) {
				break
			}
		}
	}

	leg.clearGroupLocked()
}

func (s *SenderRelay) recvLoop() {
	defer s.wg.Done()
	buf := make([]byte, 2048)
	var wireBuf [HeaderSize + MaxPayloadSize]byte
	var rtxScratch [MaxPayloadSize]byte
	var nackBlocksBuf [MaxNACKBlocks]NACKBlock
	var rtxLimiter rtxRateLimiter

	for {
		n, addr, err := s.conn.ReadFromUDPAddrPort(buf)
		if err != nil {
			if s.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		if s.cfg.Mode == ModeRaw {
			if !s.peer.validateRawAddrPort(addr) {
				s.rejectedPackets.Add(1)
				continue
			}
			pkt := make([]byte, n)
			copy(pkt, buf[:n])
			isRTCP := IsRTCPPayload(pkt)
			s.uplinkReceived.Add(1)
			s.legs[LegVideo1].writeLocalUplink(pkt)
			if s.cfg.OnUplink != nil {
				s.cfg.OnUplink(LegVideo1, pkt, isRTCP, false)
			}
			continue
		}

		// 1. Validate Magic, Version, PacketType, and framing BEFORE touching any state.
		hdr, payload, err := ParsePacket(buf[:n])
		if err != nil {
			s.rejectedPackets.Add(1)
			continue
		}
		// 2. Strictly validate SessionID BEFORE peer learning or state updates.
		if hdr.SessionID != s.cfg.SessionID {
			s.rejectedPackets.Add(1)
			continue
		}
		// 3. Validate peer IP (and port once bound/learned), learning at most once.
		_, hadPeer := s.peer.addrPort()
		remote, ok := s.peer.validateAndLearnAddrPort(addr)
		if !ok {
			s.rejectedPackets.Add(1)
			continue
		}
		if !hadPeer {
			s.wakeTick()
		}
		now := time.Now()

		switch hdr.Type {
		case TypeNACK:
			s.nacksReceived.Add(1)
			if int(hdr.LegID) >= numRelayLegs {
				continue
			}
			blocks, err := parseNACKPayloadInto(nackBlocksBuf[:0], payload)
			if err != nil {
				continue
			}
			leg := s.legs[hdr.LegID]
			rtt := s.rctl.RTT()
			budgetExhausted := false
			sendRTX := func(seq uint32) bool {
				if !rtxLimiter.allow(now) {
					s.rtxBudgetDrops.Add(1)
					budgetExhausted = true
					return false
				}
				rtxHdr, rtxPayload, ok := leg.rtxBuf.LookupForRTXInto(rtxScratch[:0], seq, now, rtt)
				if !ok {
					return true
				}
				wire, err := AppendPacket(wireBuf[:0], rtxHdr, rtxPayload)
				if err != nil {
					return true
				}
				if wn, err := s.conn.WriteToUDPAddrPort(wire, remote); err == nil {
					rtxLimiter.record(now, wn)
					s.rtxSent.Add(1)
					s.wireBytesSent.Add(uint64(wn))
					s.rctl.OnRTXSent()
				} else {
					s.handleEMSGSIZE(err)
				}
				return true
			}
			for _, b := range blocks {
				if !sendRTX(b.BaseSeq) {
					break
				}
				mask := b.Bitmask
				for i := uint32(0); mask != 0 && i < 64; i++ {
					if mask&1 != 0 {
						if !sendRTX(b.BaseSeq + 1 + i) {
							break
						}
					}
					mask >>= 1
				}
				if budgetExhausted {
					break
				}
			}

		case TypeControlPong:
			pong, err := ParsePongPayload(payload)
			if err != nil {
				continue
			}
			isPMTUDProbe := false
			s.pmtudMu.Lock()
			if s.pmtudPendingSeq != 0 {
				if pong.ProbeSeq == s.pmtudPendingSeq {
					isPMTUDProbe = true
					s.pmtudConfirmed = s.pmtudPendingSize
					s.pmtudPendingSeq = 0
					s.pmtudPendingSize = 0
					s.pmtudPendingSentAt = time.Time{}
					s.pmtudSmallPongs = 0
					s.pmtudConsecutiveMiss = 0
				} else {
					s.pmtudSmallPongs++
				}
			}
			s.pmtudMu.Unlock()
			if !isPMTUDProbe {
				rtt := time.Duration(now.UnixNano() - pong.SendTimeNS)
				if rtt > 0 && rtt < 5*time.Second {
					s.rctl.OnRTT(rtt)
				}
			}

		case TypeTelemetry:
			rep, err := ParseTelemetryPayload(payload)
			if err != nil {
				continue
			}
			s.telemetryReceived.Add(1)
			s.rctl.ApplyRemoteTelemetry(rep, now)

		case TypeUplink:
			if int(hdr.LegID) >= numRelayLegs || len(payload) > s.maxPayloadSize {
				s.rejectedPackets.Add(1)
				continue
			}
			leg := s.legs[hdr.LegID]
			if !leg.uplinkDedup.TryAccept(hdr.OuterSeq) {
				s.uplinkDupBlocked.Add(1)
				continue
			}
			isRTCP := hdr.Flags&FlagRTCP != 0 || IsRTCPPayload(payload)
			isFIR := hdr.Flags&FlagFIR != 0
			if isFIR {
				// Cancel all stale pre-FIR RTX entries and abandon any open pre-FIR
				// partial FEC group so recovery bandwidth goes straight to the new IDR.
				leg.rtxBuf.CancelAll()
				if leg.groupLen.Load() > 0 {
					leg.mu.Lock()
					if len(leg.groupBuf) > 0 {
						leg.clearGroupLocked()
					}
					leg.mu.Unlock()
				}
				s.firCancellations.Add(1)
			}
			s.uplinkReceived.Add(1)
			if s.cfg.OnUplink != nil {
				pkt := make([]byte, len(payload))
				copy(pkt, payload)
				leg.writeLocalUplink(pkt)
				s.cfg.OnUplink(hdr.LegID, pkt, isRTCP, isFIR)
			} else {
				leg.writeLocalUplink(payload)
			}
		}
	}
}

func (s *SenderRelay) nextTickDelay(now time.Time, lastPing time.Time, hasPeer bool) time.Duration {
	minDelay := s.cfg.PingInterval
	if hasPeer {
		if lastPing.IsZero() {
			minDelay = 0
		} else {
			pingRem := s.cfg.PingInterval - now.Sub(lastPing)
			if pingRem < 0 {
				pingRem = 0
			}
			if pingRem < minDelay {
				minDelay = pingRem
			}
		}
	}
	nowNS := now.UnixNano()
	if dueNS := s.audioDupQueue.nextDueNS(); dueNS > 0 {
		rem := time.Duration(dueNS - nowNS)
		if rem < 0 {
			rem = 0
		}
		if rem < minDelay {
			minDelay = rem
		}
	}
	if dueNS := s.parityPaceQueue.nextDueNS(); dueNS > 0 {
		rem := time.Duration(dueNS - nowNS)
		if rem < 0 {
			rem = 0
		}
		if rem < minDelay {
			minDelay = rem
		}
	}
	if s.cfg.Mode == ModePhase2FECRTX && hasPeer {
		for _, leg := range s.legs {
			if leg.legID == LegAudio || leg.groupLen.Load() == 0 {
				continue
			}
			if openedNS := leg.groupOpenedNS.Load(); openedNS > 0 {
				rem := s.cfg.PartialFlushDelay - time.Duration(nowNS-openedNS)
				if rem < 0 {
					rem = 0
				}
				if rem < minDelay {
					minDelay = rem
				}
			}
		}
	}
	if minDelay < minTimerDelay {
		minDelay = minTimerDelay
	}
	return minDelay
}

func (s *SenderRelay) tickLoop() {
	defer s.wg.Done()
	if s.cfg.Mode == ModeRaw {
		<-s.stopCh
		return
	}

	var lastPing time.Time
	var pingWire [HeaderSize + MaxPayloadSize]byte
	var pingBody [MaxPayloadSize]byte
	var delayedWireBuf [ParityHeaderSize + 2 + MaxPayloadSize]byte

	_, hasPeer := s.peer.addrPort()
	initialDelay := s.cfg.PingInterval
	if hasPeer {
		initialDelay = minTimerDelay
	}
	timer := time.NewTimer(initialDelay)
	defer timer.Stop()

	for {
		select {
		case <-s.stopCh:
			return
		case <-timer.C:
		case <-s.tickWakeCh:
		}
		s.tickWakeups.Add(1)
		now := time.Now()

		// 1. Drain due staggered 10ms audio 1+1 duplicates.
		for {
			wire, dstRemote, ok := s.audioDupQueue.popDue(now, delayedWireBuf[:0])
			if !ok {
				break
			}
			if dn, werr := s.conn.WriteToUDPAddrPort(wire, dstRemote); werr == nil {
				s.audioDupSent.Add(1)
				s.wireBytesSent.Add(uint64(dn))
			} else {
				s.handleEMSGSIZE(werr)
			}
		}

		// 2. Drain due paced FEC parity shards.
		for {
			wire, dstRemote, ok := s.parityPaceQueue.popDue(now, delayedWireBuf[:0])
			if !ok {
				break
			}
			if wn, werr := s.writeToRemote(wire, dstRemote); werr == nil {
				s.paritySent.Add(1)
				s.wireBytesSent.Add(uint64(wn))
			} else {
				s.handleEMSGSIZE(werr)
			}
		}

		remote, ok := s.peer.addrPort()
		if ok {
			// 3. Flush partial FEC groups on video legs (or drop if stalled past staleness guard).
			if s.cfg.Mode == ModePhase2FECRTX {
				nowNS := now.UnixNano()
				flushDelayNS := int64(s.cfg.PartialFlushDelay)
				for _, leg := range s.legs {
					if leg.legID == LegAudio || leg.groupLen.Load() == 0 {
						continue
					}
					openedNS := leg.groupOpenedNS.Load()
					if openedNS == 0 || nowNS-openedNS < flushDelayNS {
						continue
					}
					m := s.rctl.CurrentM()
					threshold := s.stalenessThreshold()
					leg.mu.Lock()
					if len(leg.groupBuf) > 0 {
						age := now.Sub(leg.groupOpenedAt)
						if age >= threshold {
							leg.clearGroupLocked()
							leg.rtxBuf.DropOlderThan(now, threshold)
							s.stalenessFlushes.Add(1)
						} else if age >= s.cfg.PartialFlushDelay {
							if m > 0 {
								s.flushGroupLocked(leg, m, remote, now)
							} else {
								leg.clearGroupLocked()
							}
						}
					}
					leg.mu.Unlock()
				}
			}

			// 4. Send clean forward timing probe (ControlPing) for physical OWRD & RTT.
			if lastPing.IsZero() || now.Sub(lastPing) >= s.cfg.PingInterval {
				pingNow := time.Now()
				lastPing = pingNow
				pSeq := s.pingSeq.Add(1)
				body := AppendPingPayload(pingBody[:0], ControlPing{
					SendTimeNS: pingNow.UnixNano(),
					ProbeSeq:   pSeq,
					RTTUS:      uint32(max(int64(0), s.rctl.LastRTT().Microseconds())),
				})
				hdr := Header{
					Magic:     ProtocolMagic,
					Version:   ProtocolVersion,
					Type:      TypeControlPing,
					SessionID: s.cfg.SessionID,
					LegID:     LegVideo1,
					OuterSeq:  pSeq,
				}
				if wire, err := AppendPacket(pingWire[:0], hdr, body); err == nil {
					if wn, err := s.writeToRemote(wire, remote); err == nil {
						s.wireBytesSent.Add(uint64(wn))
					}
				}

				// 5. Wire-compatible RFC 8899 DPLPMTUD probe: send a padded ControlPing
				// sized to effectiveMaxPayload until confirmed once. If small Pongs keep
				// arriving while 2 consecutive padded probes disappear, step down MTU.
				effMax := int(s.effectiveMaxPayload.Load())
				if effMax > MinTunnelMaxPayloadSize {
					rtt := s.rctl.RTT()
					probeInterval := 3 * rtt
					if probeInterval < pmtudMinProbeInterval {
						probeInterval = pmtudMinProbeInterval
					} else if probeInterval > pmtudMaxProbeInterval {
						probeInterval = pmtudMaxProbeInterval
					}
					missTimeout := 4 * rtt
					if missTimeout < 600*time.Millisecond {
						missTimeout = 600 * time.Millisecond
					} else if missTimeout > 1500*time.Millisecond {
						missTimeout = 1500 * time.Millisecond
					}
					fastMissWait := 2 * rtt
					if fastMissWait < 200*time.Millisecond {
						fastMissWait = 200 * time.Millisecond
					}

					var (
						needProbe   bool
						shrinkTo    int
						probeTarget int
					)
					s.pmtudMu.Lock()
					if s.pmtudConfirmed < effMax {
						if s.pmtudPendingSeq != 0 {
							elapsed := pingNow.Sub(s.pmtudPendingSentAt)
							smallPathAlive := s.pmtudSmallPongs >= pmtudSmallPongsBeforeMiss && elapsed >= fastMissWait
							if smallPathAlive || elapsed >= missTimeout {
								s.pmtudPendingSeq = 0
								s.pmtudPendingSize = 0
								s.pmtudPendingSentAt = time.Time{}
								s.pmtudSmallPongs = 0
								if smallPathAlive {
									s.pmtudConsecutiveMiss++
									if s.pmtudConsecutiveMiss >= pmtudMissesBeforeShrink {
										shrinkTo = nextLowerPMTUDPayload(effMax)
										s.pmtudConsecutiveMiss = 0
									}
								}
							}
						}
						if shrinkTo > 0 {
							effMax = shrinkTo
						}
						if s.pmtudPendingSeq == 0 && effMax > MinTunnelMaxPayloadSize &&
							(s.pmtudLastProbeAt.IsZero() || pingNow.Sub(s.pmtudLastProbeAt) >= probeInterval || shrinkTo > 0) {
							needProbe = true
							probeTarget = effMax
							s.pmtudLastProbeAt = pingNow
						}
					}
					s.pmtudMu.Unlock()

					if shrinkTo > 0 {
						s.stepDownEffectivePayload(shrinkTo)
					}
					if needProbe && probeTarget >= pingPayloadSize && probeTarget <= MaxPayloadSize {
						probeSeq := s.pingSeq.Add(1)
						probeBody := AppendPingPayload(pingBody[:0], ControlPing{
							SendTimeNS: pingNow.UnixNano(),
							ProbeSeq:   probeSeq,
							RTTUS:      uint32(max(int64(0), s.rctl.LastRTT().Microseconds())),
						})
						// Zero-pad to probeTarget bytes; ReceiverRelay parses [0:16] and echoes ProbeSeq.
						if len(probeBody) < probeTarget {
							clear(pingBody[len(probeBody):probeTarget])
							probeBody = pingBody[:probeTarget]
						}
						probeHdr := Header{
							Magic:     ProtocolMagic,
							Version:   ProtocolVersion,
							Type:      TypeControlPing,
							SessionID: s.cfg.SessionID,
							LegID:     LegVideo1,
							OuterSeq:  probeSeq,
						}
						if wire, err := AppendPacket(pingWire[:0], probeHdr, probeBody); err == nil {
							s.pmtudMu.Lock()
							s.pmtudPendingSeq = probeSeq
							s.pmtudPendingSize = probeTarget
							s.pmtudPendingSentAt = pingNow
							s.pmtudSmallPongs = 0
							s.pmtudMu.Unlock()
							if wn, werr := s.writeToRemote(wire, remote); werr == nil {
								s.wireBytesSent.Add(uint64(wn))
							} else if s.handleEMSGSIZE(werr) {
								s.pmtudMu.Lock()
								s.pmtudPendingSeq = 0
								s.pmtudPendingSize = 0
								s.pmtudConsecutiveMiss = 0
								s.pmtudMu.Unlock()
							}
						}
					}
				}
			}
		}

		timer.Reset(s.nextTickDelay(time.Now(), lastPing, ok))
	}
}

// Metrics returns a snapshot of SenderRelay statistics and RCTL state.
func (s *SenderRelay) Metrics() SenderMetrics {
	payBytes := s.payloadBytesSent.Load()
	wireBytes := s.wireBytesSent.Load()
	var overhead float64
	if payBytes > 0 && wireBytes >= payBytes {
		overhead = (float64(wireBytes-payBytes) / float64(payBytes)) * 100.0
	}
	snap := s.rctl.Snapshot()
	return SenderMetrics{
		Sent:              s.sent.Load(),
		FragmentedSent:    s.fragmentedSent.Load(),
		OversizeDrops:     s.oversizeDrops.Load(),
		ParitySent:        s.paritySent.Load(),
		RTXSent:           s.rtxSent.Load(),
		AudioDupSent:      s.audioDupSent.Load(),
		NACKsReceived:     s.nacksReceived.Load(),
		TelemetryReceived: s.telemetryReceived.Load(),
		UplinkReceived:    s.uplinkReceived.Load(),
		UplinkDupBlocked:  s.uplinkDupBlocked.Load(),
		FIRCancellations:  s.firCancellations.Load(),
		StalenessFlushes:  s.stalenessFlushes.Load(),
		RejectedPackets:   s.rejectedPackets.Load(),
		PayloadBytesSent:  payBytes,
		WireBytesSent:     wireBytes,
		OverheadPct:       overhead,
		CurrentM:          snap.CurrentM,
		PeakM:             snap.PeakM,
		CongestionEvents:  snap.CongestionEvents,
		RCTL:              snap,
	}
}

// Close stops background loops and closes all UDP sockets owned by SenderRelay.
// Lock-safe against concurrent StartIngressUDP / AttachLocalLegUDP calls.
func (s *SenderRelay) Close() error {
	s.lifecycleMu.Lock()
	if s.closed.Swap(true) {
		s.lifecycleMu.Unlock()
		return nil
	}
	close(s.stopCh)
	ingress := s.ingressConns
	s.ingressConns = nil
	for _, leg := range s.legs {
		leg.clearLocalSocket()
	}
	s.lifecycleMu.Unlock()

	var err error
	if s.cfg.KeepConnOpen && s.cfg.Conn != nil {
		// Unblock recvLoop without closing the caller-owned persistent outer socket.
		_ = s.conn.SetReadDeadline(time.Unix(1, 0))
	} else {
		err = s.conn.Close()
	}
	for _, c := range ingress {
		_ = c.Close()
	}
	s.wg.Wait()

	if s.cfg.KeepConnOpen && s.cfg.Conn != nil {
		_ = s.conn.SetReadDeadline(time.Time{})
	}
	return err
}

// ReceiverConfig configures ReceiverRelay.
type ReceiverConfig struct {
	SessionID          uint32
	Mode               RelayMode
	ListenAddr         string // Local UDP bind address (default "127.0.0.1:0")
	Conn               *net.UDPConn
	KeepConnOpen       bool
	SenderAddr         *net.UDPAddr
	AllowedPeerIP      net.IP // Optional peer IP fence before one-shot UDP port learning
	MaxPayloadSize     int    // Default 1360B; hard ceiling 1440B
	MaxActiveFECGroups int    // Hard capacity cap per leg before insert (default 128)
	DeliveryQueueSize  int    // Bounded async delivery queue capacity (default 2048)
	TelemetryInterval  time.Duration
	GapConfig          GapDetectorConfig
	RCTLConfig         RCTLConfig
	// OnDeliver receives recovered/original opaque payloads on a dedicated delivery goroutine.
	OnDeliver func(leg LegID, payload []byte, recovered bool, isRTCP bool)
	// OnDeliverMeta is an optional detailed callback also invoked on the dedicated delivery goroutine.
	OnDeliverMeta DeliverFunc
	// AllocPayload optionally supplies a buffer of length n for delivered payloads
	// (e.g., from a sync.Pool recycled by the downstream consumer). When nil, make([]byte, n) is used.
	AllocPayload func(n int) []byte
	// ReleasePayload optionally returns a buffer previously obtained from AllocPayload
	// when ReceiverRelay discards or finishes consuming it internally (e.g. fragment
	// reassembly completion/eviction, duplicate FEC recovery, or full delivery queue drop).
	ReleasePayload func([]byte)
	// Optional downstream UDP forwarding target (for live --client daemon mode).
	ForwardToAddr *net.UDPAddr
}

// ReceiverMetrics summarizes ReceiverRelay counters, recovery latencies, and RCTL state.
type ReceiverMetrics struct {
	Delivered              uint64
	DeliveredOriginal      uint64
	DuplicatesBlocked      uint64
	FECRecovered           uint64
	RTXRecovered           uint64
	Unrecovered            uint64
	NACKsSent              uint64
	TelemetrySent          uint64
	UplinkSent             uint64
	FECGroupsEvicted       uint64
	DeliveryDrops          uint64
	RejectedPackets        uint64
	RecoveryLatencySamples []time.Duration
	P50RecoveryLatency     time.Duration
	P99RecoveryLatency     time.Duration
	CongestionEvents       uint64
	RouteStepResets        uint64
	RCTL                   RCTLSnapshot
}

var (
	relayPayloadPool = sync.Pool{
		New: func() any {
			return new([MaxPayloadSize]byte)
		},
	}
	fecShardPool = sync.Pool{
		New: func() any {
			return new([2 + MaxPayloadSize]byte)
		},
	}
	rxFECGroupPool = sync.Pool{
		New: func() any {
			return new(rxFECGroup)
		},
	}
)

type rxFECGroup struct {
	groupID        uint16
	insertOrder    uint64
	baseSeq        uint32
	hasBaseSeq     bool
	k              uint8
	m              uint8
	kAuthoritative bool
	fragmented     bool
	maxOrigLen     int
	data           [MaxDataShards][]byte
	dataBufs       [MaxDataShards]*[2 + MaxPayloadSize]byte
	parity         [MaxParityShards][]byte
	parityBufs     [MaxParityShards]*[2 + MaxPayloadSize]byte
	dataCount      int
	parityCount    int
	createdAt      time.Time
	readyAt        time.Time
	waitingGrace   bool
	decoded        bool
}

func (g *rxFECGroup) release() {
	for i, bp := range g.dataBufs {
		if bp != nil {
			fecShardPool.Put(bp)
			g.dataBufs[i] = nil
		}
		g.data[i] = nil
	}
	for i, bp := range g.parityBufs {
		if bp != nil {
			fecShardPool.Put(bp)
			g.parityBufs[i] = nil
		}
		g.parity[i] = nil
	}
	*g = rxFECGroup{}
	rxFECGroupPool.Put(g)
}

type fragReassemblyEntry struct {
	msgID        uint16
	fragCount    uint8
	received     uint8
	totalBytes   int
	shards       [][]byte
	anyRecovered bool
	isRTCP       bool
	frameEnd     bool
	createdAt    time.Time
	insertOrder  uint64
}

type receiverLeg struct {
	mu             sync.Mutex
	legID          LegID
	dedup          *DedupWindow
	gap            *GapDetector
	fecGroups      map[uint16]*rxFECGroup
	fecGroupCount  atomic.Int32
	fecReadyCount  atomic.Int32
	nextGroupOrder uint64
	fragMap        map[uint16]*fragReassemblyEntry
	fragMapCount   atomic.Int32
	nextFragOrder  uint64
	nextUplinkSeq  atomic.Uint32
}

type queuedDelivery struct {
	legID     LegID
	seq       uint32
	payload   []byte
	meta      DeliveryMeta
	flushDone chan struct{}
}

// ReceiverRelay implements the client-side transparent UDP FEC/RTX receiver
// with bidirectional uplink sending, strict peer/session validation, hard FEC
// memory bounds, and non-blocking queued delivery.
type ReceiverRelay struct {
	cfg                ReceiverConfig
	maxPayloadSize     int
	maxActiveFECGroups int
	conn               *net.UDPConn
	forwardConn        *net.UDPConn
	peer               *peerGuard
	codec              *RSCodec
	rctl               *DualLayerRCTL
	legs               [numRelayLegs]*receiverLeg

	delivered         atomic.Uint64
	deliveredOriginal atomic.Uint64
	duplicatesBlocked atomic.Uint64
	fecRecovered      atomic.Uint64
	rtxRecovered      atomic.Uint64
	unrecovered       atomic.Uint64
	nacksSent         atomic.Uint64
	telemetrySent     atomic.Uint64
	uplinkSent        atomic.Uint64
	fecGroupsEvicted  atomic.Uint64
	deliveryDrops     atomic.Uint64
	rejectedPackets   atomic.Uint64

	sampleMu          sync.Mutex
	recoverySamples   [recoveryLatencyRingSize]time.Duration
	recoverySampleIdx int
	recoverySampleCnt int
	lastCongState     atomic.Uint32
	tickWakeups       atomic.Uint64

	lifecycleMu sync.Mutex
	deliverCh   chan queuedDelivery
	tickWakeCh  chan struct{}
	stopCh      chan struct{}
	closed      atomic.Bool
	prodWg      sync.WaitGroup
	deliverWg   sync.WaitGroup
}

func (r *ReceiverRelay) wakeTick() {
	select {
	case r.tickWakeCh <- struct{}{}:
	default:
	}
}

// NewReceiverRelay binds (or adopts) a UDP socket and starts the packet receiver,
// NACK/Telemetry control loop, and dedicated non-blocking delivery goroutine.
func NewReceiverRelay(cfg ReceiverConfig) (*ReceiverRelay, error) {
	if cfg.Mode != ModeRaw && cfg.SessionID == 0 {
		return nil, ErrInvalidSessionID
	}
	maxPayload, err := resolveMaxPayloadSize(cfg.MaxPayloadSize)
	if err != nil {
		return nil, err
	}
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = "127.0.0.1:0"
	}
	if cfg.TelemetryInterval <= 0 {
		cfg.TelemetryInterval = defaultTelemetryInterval
	}
	maxGroups := cfg.MaxActiveFECGroups
	if maxGroups <= 0 {
		maxGroups = DefaultMaxActiveFECGroups
	}
	queueSize := cfg.DeliveryQueueSize
	if queueSize <= 0 {
		queueSize = DefaultDeliveryQueueSize
	}
	cfg.RCTLConfig.DisableFEC = cfg.Mode != ModePhase2FECRTX

	conn := cfg.Conn
	if conn == nil {
		laddr, err := net.ResolveUDPAddr("udp", cfg.ListenAddr)
		if err != nil {
			return nil, err
		}
		conn, err = net.ListenUDP("udp", laddr)
		if err != nil {
			return nil, err
		}
		_ = conn.SetReadBuffer(udpSocketBufferBytes)
		_ = conn.SetWriteBuffer(udpSocketBufferBytes)
	} else {
		_ = conn.SetReadDeadline(time.Time{})
	}

	var fwdConn *net.UDPConn
	if cfg.ForwardToAddr != nil {
		fwdConn, err = net.DialUDP("udp", nil, cfg.ForwardToAddr)
		if err != nil {
			if cfg.Conn == nil {
				_ = conn.Close()
			}
			return nil, err
		}
		_ = fwdConn.SetWriteBuffer(udpSocketBufferBytes)
	}

	r := &ReceiverRelay{
		cfg:                cfg,
		maxPayloadSize:     maxPayload,
		maxActiveFECGroups: maxGroups,
		conn:               conn,
		forwardConn:        fwdConn,
		peer:               newPeerGuard(cfg.SenderAddr, cfg.AllowedPeerIP),
		codec:              NewRSCodec(),
		rctl:               NewDualLayerRCTL(cfg.RCTLConfig),
		deliverCh:          make(chan queuedDelivery, queueSize),
		tickWakeCh:         make(chan struct{}, 1),
		stopCh:             make(chan struct{}),
	}
	for i := 0; i < numRelayLegs; i++ {
		r.legs[i] = &receiverLeg{
			legID:     LegID(i),
			dedup:     NewDedupWindow(),
			gap:       NewGapDetector(cfg.GapConfig),
			fecGroups: make(map[uint16]*rxFECGroup, min(maxGroups, 128)),
			fragMap:   make(map[uint16]*fragReassemblyEntry),
		}
	}

	r.deliverWg.Add(1)
	go r.deliverLoop()

	r.prodWg.Add(2)
	go r.recvLoop()
	go r.tickLoop()
	return r, nil
}

// LocalAddr returns the bound UDP address of ReceiverRelay.
func (r *ReceiverRelay) LocalAddr() *net.UDPAddr {
	return r.conn.LocalAddr().(*net.UDPAddr)
}

// MaxPayloadSize returns the active per-tunnel path-MTU payload ceiling.
func (r *ReceiverRelay) MaxPayloadSize() int {
	return r.maxPayloadSize
}

// RebindPeer updates the authenticated sender UDP peer address (e.g. after an
// authenticated control-channel rebind).
func (r *ReceiverRelay) RebindPeer(addr *net.UDPAddr) {
	if addr != nil {
		r.peer.rebind(addr, addr.IP)
		r.wakeTick()
	}
}

// SetSenderAddr updates the sender UDP address of the outer tunnel.
func (r *ReceiverRelay) SetSenderAddr(addr *net.UDPAddr) {
	r.RebindPeer(addr)
}

// RCTL returns the receiver's DualLayerRCTL controller for inspection.
func (r *ReceiverRelay) RCTL() *DualLayerRCTL {
	return r.rctl
}

// SendUplink transmits an opaque uplink payload (such as client SRTCP RR, FIR,
// RCTL, LTR ACK, or uplink audio/mic) from ReceiverRelay -> SenderRelay immediately,
// bypassing video FEC batching.
//
// When isFIR is true, the packet carries FlagFIR (signaling SenderRelay to cancel
// stale pre-FIR RTX entries for that leg) and is sent duplicated 2x with identical
// OuterSeq (deduplicated at SenderRelay) for immediate keyframe delivery under loss.
func (r *ReceiverRelay) SendUplink(leg LegID, payload []byte, isRTCP bool, isFIR bool) error {
	if int(leg) >= numRelayLegs {
		return fmt.Errorf("relay: invalid legID %d", leg)
	}
	if len(payload) > r.maxPayloadSize {
		return fmt.Errorf("%w: %d > %d", ErrPayloadTooLarge, len(payload), r.maxPayloadSize)
	}
	if r.closed.Load() {
		return net.ErrClosed
	}
	sender, ok := r.peer.addrPort()
	if !ok {
		return errors.New("relay: receiver sender UDP address not configured")
	}

	if r.cfg.Mode == ModeRaw {
		if _, err := r.conn.WriteToUDPAddrPort(payload, sender); err != nil {
			return err
		}
		r.uplinkSent.Add(1)
		return nil
	}

	seq := r.legs[leg].nextUplinkSeq.Add(1)
	var flags uint8 = FlagUplink
	if isRTCP {
		flags |= FlagRTCP
	}
	if isFIR {
		flags |= FlagFIR
	}

	hdr := Header{
		Magic:     ProtocolMagic,
		Version:   ProtocolVersion,
		Type:      TypeUplink,
		SessionID: r.cfg.SessionID,
		LegID:     leg,
		Flags:     flags,
		OuterSeq:  seq,
	}

	var wireBuf [HeaderSize + MaxPayloadSize]byte
	wire, err := AppendPacket(wireBuf[:0], hdr, payload)
	if err != nil {
		return err
	}
	if _, err := r.conn.WriteToUDPAddrPort(wire, sender); err != nil {
		return err
	}
	r.uplinkSent.Add(1)

	if isFIR {
		dupHdr := hdr
		dupHdr.Flags |= FlagDuplicate
		if dupWire, derr := AppendPacket(wireBuf[:0], dupHdr, payload); derr == nil {
			_, _ = r.conn.WriteToUDPAddrPort(dupWire, sender)
		}
	}
	return nil
}

// Drain expires any remaining pending gaps and waits for all already-enqueued
// deliveries on the async delivery goroutine to complete.
func (r *ReceiverRelay) Drain() {
	now := time.Now()
	for _, leg := range r.legs {
		if expired := leg.gap.DrainRemaining(); expired > 0 {
			r.unrecovered.Add(uint64(expired))
			r.rctl.OnUnrecoveredLoss(expired, now)
		}
	}
	done := make(chan struct{})
	r.lifecycleMu.Lock()
	if r.closed.Load() {
		r.lifecycleMu.Unlock()
		return
	}
	var enqueued bool
	select {
	case r.deliverCh <- queuedDelivery{flushDone: done}:
		enqueued = true
	case <-r.stopCh:
	}
	r.lifecycleMu.Unlock()
	if !enqueued {
		return
	}
	select {
	case <-done:
	case <-r.stopCh:
	}
}

func (r *ReceiverRelay) deliverLoop() {
	defer r.deliverWg.Done()
	for item := range r.deliverCh {
		if item.flushDone != nil {
			close(item.flushDone)
			continue
		}
		if r.forwardConn != nil {
			_, _ = r.forwardConn.Write(item.payload)
		}
		if r.cfg.OnDeliver != nil {
			r.cfg.OnDeliver(item.legID, item.payload, item.meta.Recovered, item.meta.IsRTCP)
		}
		if r.cfg.OnDeliverMeta != nil {
			r.cfg.OnDeliverMeta(item.legID, item.seq, item.payload, item.meta)
		}
		if r.cfg.OnDeliver == nil && r.cfg.OnDeliverMeta == nil {
			r.releasePayload(item.payload)
		}
	}
}

func (r *ReceiverRelay) allocPayload(n int) []byte {
	if r.cfg.AllocPayload != nil {
		return r.cfg.AllocPayload(n)
	}
	return make([]byte, n)
}

func (r *ReceiverRelay) allocFragShard(n int) []byte {
	if r.cfg.AllocPayload != nil {
		return r.cfg.AllocPayload(n)
	}
	if n <= MaxPayloadSize {
		bp := relayPayloadPool.Get().(*[MaxPayloadSize]byte)
		return bp[:n]
	}
	return make([]byte, n)
}

func (r *ReceiverRelay) releasePayload(b []byte) {
	if b == nil {
		return
	}
	if r.cfg.ReleasePayload != nil {
		r.cfg.ReleasePayload(b)
		return
	}
	if r.cfg.AllocPayload == nil && cap(b) == MaxPayloadSize {
		relayPayloadPool.Put((*[MaxPayloadSize]byte)(b[:MaxPayloadSize]))
	}
}

func (r *ReceiverRelay) releaseFragShards(shards [][]byte) {
	for i, s := range shards {
		if s != nil {
			r.releasePayload(s)
			shards[i] = nil
		}
	}
}

func (r *ReceiverRelay) recvLoop() {
	defer r.prodWg.Done()
	buf := make([]byte, 2048)
	var pongWire [HeaderSize + pongPayloadSize]byte
	var pongBody [pongPayloadSize]byte

	for {
		n, addr, err := r.conn.ReadFromUDPAddrPort(buf)
		if err != nil {
			if r.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		now := time.Now()

		if r.cfg.Mode == ModeRaw {
			if !r.peer.validateRawAddrPort(addr) {
				r.rejectedPackets.Add(1)
				continue
			}
			pkt := r.allocPayload(n)
			copy(pkt, buf[:n])
			r.delivered.Add(1)
			r.deliveredOriginal.Add(1)
			r.emitDelivery(LegVideo1, 0, pkt, DeliveryMeta{
				Method:       DeliveredOriginal,
				IsRTCP:       IsRTCPPayload(pkt),
				Recovered:    false,
				CleanForRCTL: true,
			})
			continue
		}

		// 1. Validate Magic, Version, PacketType, and framing BEFORE touching any state.
		hdr, payload, err := ParsePacket(buf[:n])
		if err != nil {
			r.rejectedPackets.Add(1)
			continue
		}
		// 2. Strictly validate SessionID BEFORE peer learning, dedup, FEC, RTT, or RCTL.
		if hdr.SessionID != r.cfg.SessionID {
			r.rejectedPackets.Add(1)
			continue
		}
		// 3. Validate peer IP (and port once bound/learned), learning at most once.
		_, hadPeer := r.peer.addrPort()
		replyAddr, ok := r.peer.validateAndLearnAddrPort(addr)
		if !ok {
			r.rejectedPackets.Add(1)
			continue
		}
		if !hadPeer {
			r.wakeTick()
		}

		switch hdr.Type {
		case TypeControlPing:
			ping, err := ParsePingPayload(payload)
			if err != nil {
				continue
			}
			if ping.RTTUS > 0 {
				r.rctl.OnRTT(time.Duration(ping.RTTUS) * time.Microsecond)
			}
			r.rctl.OnPhysicalTimingProbe(ping.SendTimeNS, now.UnixNano(), now)
			if uint32(r.rctl.CongestionSignal()) != r.lastCongState.Load() {
				r.wakeTick()
			}
			if replyAddr.IsValid() {
				body := AppendPongPayload(pongBody[:0], ControlPong{
					SendTimeNS: ping.SendTimeNS,
					RecvTimeNS: now.UnixNano(),
					ProbeSeq:   ping.ProbeSeq,
				})
				pHdr := Header{
					Magic:     ProtocolMagic,
					Version:   ProtocolVersion,
					Type:      TypeControlPong,
					SessionID: hdr.SessionID,
					LegID:     hdr.LegID,
					OuterSeq:  ping.ProbeSeq,
				}
				if wire, err := AppendPacket(pongWire[:0], pHdr, body); err == nil {
					_, _ = r.conn.WriteToUDPAddrPort(wire, replyAddr)
				}
			}

		case TypeData:
			if int(hdr.LegID) >= numRelayLegs || len(payload) > r.maxPayloadSize {
				r.rejectedPackets.Add(1)
				continue
			}
			r.handleDataPacket(r.legs[hdr.LegID], hdr, payload, now, false)

		case TypeRTX:
			if int(hdr.LegID) >= numRelayLegs || len(payload) > r.maxPayloadSize {
				r.rejectedPackets.Add(1)
				continue
			}
			r.handleDataPacket(r.legs[hdr.LegID], hdr, payload, now, true)

		case TypeFECParity:
			if int(hdr.LegID) >= numRelayLegs || int(hdr.OrigLen) > r.maxPayloadSize {
				r.rejectedPackets.Add(1)
				continue
			}
			r.handleParityPacket(r.legs[hdr.LegID], hdr, payload, now)
		}
	}
}

type pendingDelivery struct {
	seq        uint32
	payload    []byte
	meta       DeliveryMeta
	fragmented bool
}

func (r *ReceiverRelay) routeOrReassemble(leg *receiverLeg, d pendingDelivery, now time.Time) (pendingDelivery, bool) {
	if !d.fragmented {
		return d, true
	}
	msgID, idx, count, data, ok := ParseFragmentHeader(d.payload)
	if !ok {
		r.releasePayload(d.payload)
		return pendingDelivery{}, false
	}

	var toRelease [][]byte
	leg.mu.Lock()
	entry, exists := leg.fragMap[msgID]
	if !exists || entry.fragCount != count {
		if exists && entry.fragCount != count {
			toRelease = entry.shards
		}
		if !exists && len(leg.fragMap) >= maxReassemblyMsgs {
			var (
				victimID uint16
				victim   *fragReassemblyEntry
			)
			for id, e := range leg.fragMap {
				if victim == nil || e.createdAt.Before(victim.createdAt) ||
					(e.createdAt.Equal(victim.createdAt) && e.insertOrder < victim.insertOrder) {
					victimID, victim = id, e
				}
			}
			if victim != nil {
				delete(leg.fragMap, victimID)
				toRelease = victim.shards
			}
		}
		leg.nextFragOrder++
		entry = &fragReassemblyEntry{
			msgID:       msgID,
			fragCount:   count,
			shards:      make([][]byte, count),
			createdAt:   now,
			insertOrder: leg.nextFragOrder,
		}
		leg.fragMap[msgID] = entry
		leg.fragMapCount.Store(int32(len(leg.fragMap)))
	}
	var dupBuf []byte
	if entry.shards[idx] == nil {
		// Store full d.payload so releasePayload returns the original pooled slice.
		entry.shards[idx] = d.payload
		entry.received++
		entry.totalBytes += len(data)
	} else {
		dupBuf = d.payload
	}
	if d.meta.Recovered {
		entry.anyRecovered = true
	}
	if d.meta.IsRTCP {
		entry.isRTCP = true
	}
	if idx == count-1 && d.meta.FrameEnd {
		entry.frameEnd = true
	}
	if entry.received < entry.fragCount {
		leg.mu.Unlock()
		if dupBuf != nil {
			r.releasePayload(dupBuf)
		}
		if toRelease != nil {
			r.releaseFragShards(toRelease)
		}
		return pendingDelivery{}, false
	}
	delete(leg.fragMap, msgID)
	leg.fragMapCount.Store(int32(len(leg.fragMap)))
	shards := entry.shards
	totalBytes := entry.totalBytes
	anyRecovered := entry.anyRecovered
	isRTCP := entry.isRTCP
	frameEnd := entry.frameEnd
	leg.mu.Unlock()

	if dupBuf != nil {
		r.releasePayload(dupBuf)
	}
	if toRelease != nil {
		r.releaseFragShards(toRelease)
	}

	if totalBytes > MaxIngressDatagramSize {
		r.releaseFragShards(shards)
		return pendingDelivery{}, false
	}
	full := make([]byte, 0, totalBytes)
	for _, s := range shards {
		full = append(full, s[FragmentHeaderSize:]...)
	}
	r.releaseFragShards(shards)
	if !isRTCP {
		isRTCP = IsRTCPPayload(full)
	}
	meta := d.meta
	meta.FrameEnd = frameEnd
	meta.IsRTCP = isRTCP
	meta.Recovered = anyRecovered
	meta.CleanForRCTL = !anyRecovered
	if !anyRecovered {
		meta.Method = DeliveredOriginal
	} else if meta.Method == DeliveredOriginal {
		meta.Method = DeliveredFEC
	}
	return pendingDelivery{
		seq:     d.seq,
		payload: full,
		meta:    meta,
	}, true
}

func (r *ReceiverRelay) handleDataPacket(leg *receiverLeg, hdr Header, rawPayload []byte, now time.Time, isRTX bool) {
	isFrag := hdr.Reserved&ExtFlagFragmented != 0
	isRTCP := hdr.Flags&FlagRTCP != 0 || (!isFrag && IsRTCPPayload(rawPayload))
	isDup := !isRTX && hdr.Flags&FlagDuplicate != 0
	allocBuf := func(n int) []byte {
		if isFrag {
			return r.allocFragShard(n)
		}
		return r.allocPayload(n)
	}

	var toDeliverBuf [MaxDataShards + 1]pendingDelivery
	toDeliver := toDeliverBuf[:0]

	switch {
	case !isRTX && !isDup:
		// Clean original physical transmission: update per-leg physical loss tracker & gap detector.
		r.rctl.OnOriginalPacketForLeg(hdr.LegID, hdr.OuterSeq, now)
		prevPending := leg.gap.PendingCount()
		leg.gap.OnOriginalSeq(hdr.OuterSeq, now, hdr.FECM > 0, leg.dedup.HasSeen)
		if leg.gap.PendingCount() > prevPending {
			r.wakeTick()
		}

		if leg.dedup.TryAccept(hdr.OuterSeq) {
			pktCopy := allocBuf(len(rawPayload))
			copy(pktCopy, rawPayload)
			r.delivered.Add(1)
			r.deliveredOriginal.Add(1)
			toDeliver = append(toDeliver, pendingDelivery{
				seq:        hdr.OuterSeq,
				payload:    pktCopy,
				fragmented: isFrag,
				meta: DeliveryMeta{
					Method:       DeliveredOriginal,
					FrameEnd:     hdr.Flags&FlagFrameEnd != 0,
					IsRTCP:       isRTCP,
					Recovered:    false,
					CleanForRCTL: true,
				},
			})
		} else {
			r.duplicatesBlocked.Add(1)
		}

	case isDup:
		// 1+1 redundant duplicate (e.g. LegAudio protection): do not mask physical loss
		// in physTrackers; cancel pending gaps and deliver at-most-once if primary was dropped.
		_, _ = leg.gap.MarkReceived(hdr.OuterSeq)
		if leg.dedup.TryAccept(hdr.OuterSeq) {
			pktCopy := allocBuf(len(rawPayload))
			copy(pktCopy, rawPayload)
			r.delivered.Add(1)
			r.fecRecovered.Add(1)
			r.recordRecoveryLatency(0)
			r.rctl.OnRecoveredPacket(DeliveredFEC, 0, now)
			toDeliver = append(toDeliver, pendingDelivery{
				seq:        hdr.OuterSeq,
				payload:    pktCopy,
				fragmented: isFrag,
				meta: DeliveryMeta{
					Method:       DeliveredFEC,
					FrameEnd:     hdr.Flags&FlagFrameEnd != 0,
					IsRTCP:       isRTCP,
					Recovered:    true,
					CleanForRCTL: false,
				},
			})
		} else {
			r.duplicatesBlocked.Add(1)
		}

	default:
		// RTX retransmission: never counted as clean physical arrival and never fed to CleanOWRD.
		detectedAt, wasMissing := leg.gap.MarkReceived(hdr.OuterSeq)
		var recLat time.Duration
		if wasMissing && !detectedAt.IsZero() {
			recLat = now.Sub(detectedAt)
		}
		if leg.dedup.TryAccept(hdr.OuterSeq) {
			pktCopy := allocBuf(len(rawPayload))
			copy(pktCopy, rawPayload)
			r.delivered.Add(1)
			r.rtxRecovered.Add(1)
			r.recordRecoveryLatency(recLat)
			r.rctl.OnRecoveredPacket(DeliveredRTX, recLat, now)
			toDeliver = append(toDeliver, pendingDelivery{
				seq:        hdr.OuterSeq,
				payload:    pktCopy,
				fragmented: isFrag,
				meta: DeliveryMeta{
					Method:          DeliveredRTX,
					RecoveryLatency: recLat,
					FrameEnd:        hdr.Flags&FlagFrameEnd != 0,
					IsRTCP:          isRTCP,
					Recovered:       true,
					CleanForRCTL:    false,
				},
			})
		} else {
			r.duplicatesBlocked.Add(1)
		}
	}

	// Feed both original and RTX-recovered video packets into the FEC group table
	// (RTCP and 1+1 audio packets have FECM == 0 and bypass FEC cleanly).
	// Critically, FEC stores its own isolated pooled copy of rawPayload so in-place
	// SRTP decryption on the delivered slice can never race with or corrupt RS-FEC decode!
	if hdr.FECM > 0 && hdr.FECK > 0 && hdr.FECK <= MaxDataShards && hdr.FECIdx < hdr.FECK {
		leg.mu.Lock()
		grp, evicted := leg.getOrCreateGroupLocked(hdr.FECGroupID, now, r.maxActiveFECGroups)
		if evicted > 0 {
			r.fecGroupsEvicted.Add(uint64(evicted))
		}
		if !grp.decoded {
			if !grp.hasBaseSeq {
				grp.baseSeq = hdr.OuterSeq - uint32(hdr.FECIdx)
				grp.hasBaseSeq = true
			}
			if !grp.kAuthoritative {
				grp.k = hdr.FECK
				grp.m = hdr.FECM
			}
			if isFrag {
				grp.fragmented = true
			}
			if grp.data[hdr.FECIdx] == nil {
				bp := fecShardPool.Get().(*[2 + MaxPayloadSize]byte)
				fecCopy := bp[:len(rawPayload)]
				copy(fecCopy, rawPayload)
				grp.dataBufs[hdr.FECIdx] = bp
				grp.data[hdr.FECIdx] = fecCopy
				grp.dataCount++
			}
			if len(rawPayload) > grp.maxOrigLen && !grp.kAuthoritative {
				grp.maxOrigLen = len(rawPayload)
			}
			toDeliver = r.attemptFECDecodeLocked(leg, grp, now, false, toDeliver)
		}
		leg.mu.Unlock()
	}

	for _, d := range toDeliver {
		if out, ok := r.routeOrReassemble(leg, d, now); ok {
			r.emitDelivery(leg.legID, out.seq, out.payload, out.meta)
		}
	}
}

func (r *ReceiverRelay) handleParityPacket(leg *receiverLeg, hdr Header, rawParity []byte, now time.Time) {
	if hdr.FECK < 1 || hdr.FECK > MaxDataShards || hdr.FECM < 1 || hdr.FECM > MaxParityShards || hdr.FECIdx >= hdr.FECM {
		return
	}

	var toDeliverBuf [MaxDataShards]pendingDelivery
	toDeliver := toDeliverBuf[:0]

	leg.mu.Lock()
	grp, evicted := leg.getOrCreateGroupLocked(hdr.FECGroupID, now, r.maxActiveFECGroups)
	if evicted > 0 {
		r.fecGroupsEvicted.Add(uint64(evicted))
	}
	if !grp.decoded {
		grp.baseSeq = hdr.OuterSeq
		grp.hasBaseSeq = true
		grp.k = hdr.FECK
		grp.m = hdr.FECM
		grp.kAuthoritative = true
		grp.maxOrigLen = int(hdr.OrigLen)
		if hdr.Reserved&ExtFlagFragmented != 0 {
			grp.fragmented = true
		}
		if grp.parity[hdr.FECIdx] == nil {
			bp := fecShardPool.Get().(*[2 + MaxPayloadSize]byte)
			shardCopy := bp[:len(rawParity)]
			copy(shardCopy, rawParity)
			grp.parityBufs[hdr.FECIdx] = bp
			grp.parity[hdr.FECIdx] = shardCopy
			grp.parityCount++
		}
		toDeliver = r.attemptFECDecodeLocked(leg, grp, now, false, toDeliver)
	}
	leg.mu.Unlock()

	for _, d := range toDeliver {
		if out, ok := r.routeOrReassemble(leg, d, now); ok {
			r.emitDelivery(leg.legID, out.seq, out.payload, out.meta)
		}
	}
}

// getOrCreateGroupLocked enforces the hard maxActiveFECGroups capacity cap BEFORE
// inserting a new group, evicting the oldest group by createdAt/insertOrder so
// bursts can never grow FEC table memory unboundedly.
func (leg *receiverLeg) getOrCreateGroupLocked(groupID uint16, now time.Time, maxGroups int) (grp *rxFECGroup, evicted int) {
	if existing, ok := leg.fecGroups[groupID]; ok {
		return existing, 0
	}
	if maxGroups < 1 {
		maxGroups = DefaultMaxActiveFECGroups
	}
	for len(leg.fecGroups) >= maxGroups {
		var (
			victimID   uint16
			victim     *rxFECGroup
			hasDecoded bool
		)
		for id, g := range leg.fecGroups {
			if victim == nil {
				victimID, victim = id, g
				hasDecoded = g.decoded
				continue
			}
			// Prefer evicting already-decoded groups first; within the same class,
			// evict oldest createdAt (tie-break by monotonic insertOrder).
			if g.decoded && !hasDecoded {
				victimID, victim = id, g
				hasDecoded = true
				continue
			}
			if !g.decoded && hasDecoded {
				continue
			}
			if g.createdAt.Before(victim.createdAt) ||
				(g.createdAt.Equal(victim.createdAt) && g.insertOrder < victim.insertOrder) {
				victimID, victim = id, g
			}
		}
		if victim == nil {
			break
		}
		if victim.waitingGrace {
			victim.waitingGrace = false
			leg.fecReadyCount.Add(-1)
		}
		delete(leg.fecGroups, victimID)
		victim.release()
		evicted++
	}

	leg.nextGroupOrder++
	grp = rxFECGroupPool.Get().(*rxFECGroup)
	grp.groupID = groupID
	grp.insertOrder = leg.nextGroupOrder
	grp.createdAt = now
	leg.fecGroups[groupID] = grp
	leg.fecGroupCount.Store(int32(len(leg.fecGroups)))
	return grp, evicted
}

func (r *ReceiverRelay) attemptFECDecodeLocked(leg *receiverLeg, grp *rxFECGroup, now time.Time, force bool, dst []pendingDelivery) []pendingDelivery {
	if grp.decoded || !grp.hasBaseSeq || !grp.kAuthoritative {
		return dst
	}
	k := int(grp.k)
	m := int(grp.m)
	if k < 1 || k > MaxDataShards || m < 1 || m > MaxParityShards {
		return dst
	}

	presentData := 0
	for j := 0; j < k; j++ {
		if grp.data[j] != nil {
			presentData++
		}
	}
	if presentData == k {
		grp.decoded = true
		if grp.waitingGrace {
			grp.waitingGrace = false
			leg.fecReadyCount.Add(-1)
		}
		return dst
	}
	if presentData+grp.parityCount < k {
		return dst
	}

	// Avoid blind 3ms fixed stall once k shards are available:
	// Decode immediately when forced, when excess parity confirms coverage, when
	// packets past the end of this group have already arrived (reorder confirmed),
	// or when a NACK has already fired for a missing slot in this group.
	// Otherwise hold only a brief 1ms reorder grace before tickLoop forces decode.
	if !force {
		postGroupArrived := false
		if highestSeq, hasHigh := leg.gap.HighestSeq(); hasHigh {
			postGroupArrived = int32(highestSeq-(grp.baseSeq+uint32(k))) >= 0
		}
		canDecodeNow := presentData+grp.parityCount > k ||
			postGroupArrived ||
			leg.gap.HasNACKedInRange(grp.baseSeq, uint32(k))
		if !canDecodeNow {
			if grp.readyAt.IsZero() {
				grp.readyAt = now
			}
			if now.Sub(grp.readyAt) < defaultFECDecodeGrace {
				if !grp.waitingGrace {
					grp.waitingGrace = true
					leg.fecReadyCount.Add(1)
					r.wakeTick()
				}
				return dst
			}
		}
	}

	allocOut := r.allocPayload
	if grp.fragmented {
		allocOut = r.allocFragShard
	}
	var completeBuf [MaxDataShards][]byte
	var recIdxBuf [MaxDataShards]int
	complete, recoveredIdx, err := r.codec.decodeGroupInto(allocOut, completeBuf[:0], recIdxBuf[:0], k, m, grp.data[:k], grp.parity[:m], grp.maxOrigLen)
	if err != nil {
		return dst
	}
	grp.decoded = true
	if grp.waitingGrace {
		grp.waitingGrace = false
		leg.fecReadyCount.Add(-1)
	}

	for _, idx := range recoveredIdx {
		seq := grp.baseSeq + uint32(idx)
		recPayload := complete[idx]

		detectedAt, wasMissing := leg.gap.MarkReceived(seq)
		var recLat time.Duration
		if wasMissing && !detectedAt.IsZero() {
			recLat = now.Sub(detectedAt)
		} else if !grp.createdAt.IsZero() {
			recLat = now.Sub(grp.createdAt)
		}
		if recLat < 0 {
			recLat = 0
		}

		if leg.dedup.TryAccept(seq) {
			r.delivered.Add(1)
			r.fecRecovered.Add(1)
			r.recordRecoveryLatency(recLat)
			r.rctl.OnRecoveredPacket(DeliveredFEC, recLat, now)
			dst = append(dst, pendingDelivery{
				seq:        seq,
				payload:    recPayload,
				fragmented: grp.fragmented,
				meta: DeliveryMeta{
					Method:          DeliveredFEC,
					RecoveryLatency: recLat,
					IsRTCP:          !grp.fragmented && IsRTCPPayload(recPayload),
					Recovered:       true,
					CleanForRCTL:    false,
				},
			})
		} else {
			r.releasePayload(recPayload)
			r.duplicatesBlocked.Add(1)
		}
	}
	return dst
}

func (r *ReceiverRelay) emitDelivery(legID LegID, seq uint32, payload []byte, meta DeliveryMeta) {
	select {
	case <-r.stopCh:
		r.releasePayload(payload)
		return
	default:
	}
	select {
	case r.deliverCh <- queuedDelivery{
		legID:   legID,
		seq:     seq,
		payload: payload,
		meta:    meta,
	}:
	case <-r.stopCh:
		r.releasePayload(payload)
	default:
		r.deliveryDrops.Add(1)
		r.releasePayload(payload)
	}
}

func (r *ReceiverRelay) recordRecoveryLatency(d time.Duration) {
	if d < 0 {
		d = 0
	}
	r.sampleMu.Lock()
	r.recoverySamples[r.recoverySampleIdx] = d
	r.recoverySampleIdx = (r.recoverySampleIdx + 1) % recoveryLatencyRingSize
	if r.recoverySampleCnt < recoveryLatencyRingSize {
		r.recoverySampleCnt++
	}
	r.sampleMu.Unlock()
}

func (r *ReceiverRelay) nextTickDelay(now time.Time, lastTelemetry time.Time, hasSender bool) time.Duration {
	minDelay := r.cfg.TelemetryInterval
	if hasSender {
		if uint32(r.rctl.CongestionSignal()) != r.lastCongState.Load() {
			return minTimerDelay
		}
		if lastTelemetry.IsZero() {
			minDelay = 0
		} else {
			telRem := r.cfg.TelemetryInterval - now.Sub(lastTelemetry)
			if telRem < 0 {
				telRem = 0
			}
			if telRem < minDelay {
				minDelay = telRem
			}
		}
	}
	for _, leg := range r.legs {
		if leg.fecReadyCount.Load() > 0 {
			if defaultFECDecodeGrace < minDelay {
				minDelay = defaultFECDecodeGrace
			}
		} else if leg.gap.PendingCount() > 0 {
			if activeGapTickInterval < minDelay {
				minDelay = activeGapTickInterval
			}
		}
	}
	if minDelay < minTimerDelay {
		minDelay = minTimerDelay
	}
	return minDelay
}

func (r *ReceiverRelay) tickLoop() {
	defer r.prodWg.Done()
	if r.cfg.Mode == ModeRaw {
		<-r.stopCh
		return
	}

	var lastTelemetry time.Time
	var nackWire [HeaderSize + MaxPayloadSize]byte
	var nackBody [MaxPayloadSize]byte
	var nackBlocksBuf [MaxNACKBlocks]NACKBlock
	var telWire [HeaderSize + telemetryWireSize]byte
	var telBody [telemetryWireSize]byte
	var fecDeliveries []pendingDelivery
	var expiredFragShards [][][]byte

	_, hasInitSender := r.peer.addrPort()
	initialDelay := r.cfg.TelemetryInterval
	if hasInitSender {
		initialDelay = minTimerDelay
	}
	timer := time.NewTimer(initialDelay)
	defer timer.Stop()

	for {
		select {
		case <-r.stopCh:
			return
		case <-timer.C:
		case <-r.tickWakeCh:
		}
		r.tickWakeups.Add(1)
		now := time.Now()
		sender, hasSender := r.peer.addrPort()
		rtt := r.rctl.RTT()

		for _, leg := range r.legs {
			if leg.fecGroupCount.Load() > 0 || leg.fragMapCount.Load() > 0 {
				fecDeliveries = fecDeliveries[:0]
				expiredFragShards = expiredFragShards[:0]
				leg.mu.Lock()
				for id, g := range leg.fecGroups {
					if !g.decoded && !g.readyAt.IsZero() && now.Sub(g.readyAt) >= defaultFECDecodeGrace {
						fecDeliveries = r.attemptFECDecodeLocked(leg, g, now, true, fecDeliveries)
					}
					age := now.Sub(g.createdAt)
					if (g.decoded && age > 50*time.Millisecond) || age > defaultRxFECGroupTTL {
						if g.waitingGrace {
							g.waitingGrace = false
							leg.fecReadyCount.Add(-1)
						}
						delete(leg.fecGroups, id)
						g.release()
					}
				}
				leg.fecGroupCount.Store(int32(len(leg.fecGroups)))
				for id, entry := range leg.fragMap {
					if now.Sub(entry.createdAt) > defaultReassemblyTTL {
						expiredFragShards = append(expiredFragShards, entry.shards)
						delete(leg.fragMap, id)
					}
				}
				leg.fragMapCount.Store(int32(len(leg.fragMap)))
				leg.mu.Unlock()
				for _, shards := range expiredFragShards {
					r.releaseFragShards(shards)
				}
				clear(expiredFragShards)
				for _, d := range fecDeliveries {
					if out, ok := r.routeOrReassemble(leg, d, now); ok {
						r.emitDelivery(leg.legID, out.seq, out.payload, out.meta)
					}
				}
				clear(fecDeliveries)
			}

			blocks, expired := leg.gap.PollNACKsInto(nackBlocksBuf[:0], now, rtt)
			if expired > 0 {
				r.unrecovered.Add(uint64(expired))
				r.rctl.OnUnrecoveredLoss(expired, now)
			}
			if len(blocks) > 0 && hasSender {
				body := AppendNACKPayload(nackBody[:0], blocks)
				hdr := Header{
					Magic:     ProtocolMagic,
					Version:   ProtocolVersion,
					Type:      TypeNACK,
					SessionID: r.cfg.SessionID,
					LegID:     leg.legID,
				}
				if wire, err := AppendPacket(nackWire[:0], hdr, body); err == nil {
					if _, err := r.conn.WriteToUDPAddrPort(wire, sender); err == nil {
						r.nacksSent.Add(1)
					}
				}
			}
		}

		congNow := uint32(r.rctl.CongestionSignal())
		prevCong := r.lastCongState.Swap(congNow)
		if hasSender && (congNow != prevCong || lastTelemetry.IsZero() || now.Sub(lastTelemetry) >= r.cfg.TelemetryInterval) {
			lastTelemetry = now
			rep := r.rctl.BuildTelemetryReport(now)
			body := AppendTelemetryPayload(telBody[:0], rep)
			hdr := Header{
				Magic:     ProtocolMagic,
				Version:   ProtocolVersion,
				Type:      TypeTelemetry,
				SessionID: r.cfg.SessionID,
				LegID:     LegVideo1,
			}
			if wire, err := AppendPacket(telWire[:0], hdr, body); err == nil {
				if _, err := r.conn.WriteToUDPAddrPort(wire, sender); err == nil {
					r.telemetrySent.Add(1)
				}
			}
		}

		timer.Reset(r.nextTickDelay(time.Now(), lastTelemetry, hasSender))
	}
}

// ActiveFECGroups returns the current number of active FEC groups stored for legID.
func (r *ReceiverRelay) ActiveFECGroups(legID LegID) int {
	if int(legID) >= numRelayLegs {
		return 0
	}
	return int(r.legs[legID].fecGroupCount.Load())
}

// RecoveryCounters returns the lock-free cumulative FEC recovered, RTX recovered,
// and duplicate-blocked counters without copying or sorting latency samples.
func (r *ReceiverRelay) RecoveryCounters() (fecRecovered, rtxRecovered, dupBlocked uint64) {
	return r.fecRecovered.Load(), r.rtxRecovered.Load(), r.duplicatesBlocked.Load()
}

// Metrics returns a snapshot of ReceiverRelay counters, recovery percentiles, and RCTL state.
func (r *ReceiverRelay) Metrics() ReceiverMetrics {
	r.sampleMu.Lock()
	cnt := r.recoverySampleCnt
	var samples []time.Duration
	if cnt > 0 {
		samples = make([]time.Duration, cnt)
		if cnt < recoveryLatencyRingSize {
			copy(samples, r.recoverySamples[:cnt])
		} else {
			copy(samples, r.recoverySamples[r.recoverySampleIdx:])
			copy(samples[recoveryLatencyRingSize-r.recoverySampleIdx:], r.recoverySamples[:r.recoverySampleIdx])
		}
	}
	r.sampleMu.Unlock()

	var p50, p99 time.Duration
	if len(samples) > 0 {
		slices.Sort(samples)
		p50 = samples[len(samples)/2]
		p99Idx := int(float64(len(samples)-1) * 0.99)
		p99 = samples[p99Idx]
	}

	snap := r.rctl.Snapshot()
	return ReceiverMetrics{
		Delivered:              r.delivered.Load(),
		DeliveredOriginal:      r.deliveredOriginal.Load(),
		DuplicatesBlocked:      r.duplicatesBlocked.Load(),
		FECRecovered:           r.fecRecovered.Load(),
		RTXRecovered:           r.rtxRecovered.Load(),
		Unrecovered:            r.unrecovered.Load(),
		NACKsSent:              r.nacksSent.Load(),
		TelemetrySent:          r.telemetrySent.Load(),
		UplinkSent:             r.uplinkSent.Load(),
		FECGroupsEvicted:       r.fecGroupsEvicted.Load(),
		DeliveryDrops:          r.deliveryDrops.Load(),
		RejectedPackets:        r.rejectedPackets.Load(),
		RecoveryLatencySamples: samples,
		P50RecoveryLatency:     p50,
		P99RecoveryLatency:     p99,
		CongestionEvents:       snap.CongestionEvents,
		RouteStepResets:        snap.RouteStepResets,
		RCTL:                   snap,
	}
}

// Close stops producer loops, drains and stops the dedicated delivery goroutine
// without deadlocking if OnDeliver triggers async teardown, and closes owned UDP sockets.
func (r *ReceiverRelay) Close() error {
	if r.closed.Swap(true) {
		return nil
	}
	close(r.stopCh)

	var err error
	if r.cfg.KeepConnOpen && r.cfg.Conn != nil {
		_ = r.conn.SetReadDeadline(time.Unix(1, 0))
	} else {
		err = r.conn.Close()
	}

	// Wait for recvLoop and tickLoop to exit before closing deliverCh so no
	// producer can ever send on a closed channel. Guard close(r.deliverCh) with
	// lifecycleMu so concurrent Drain() calls cannot send on a closed channel.
	r.prodWg.Wait()
	r.lifecycleMu.Lock()
	close(r.deliverCh)
	r.lifecycleMu.Unlock()
	r.deliverWg.Wait()

	for _, leg := range r.legs {
		leg.mu.Lock()
		for id, g := range leg.fecGroups {
			if g.waitingGrace {
				g.waitingGrace = false
				leg.fecReadyCount.Add(-1)
			}
			delete(leg.fecGroups, id)
			g.release()
		}
		leg.fecGroupCount.Store(0)
		leg.fecReadyCount.Store(0)
		for _, entry := range leg.fragMap {
			r.releaseFragShards(entry.shards)
		}
		clear(leg.fragMap)
		leg.fragMapCount.Store(0)
		leg.mu.Unlock()
	}

	if r.forwardConn != nil {
		_ = r.forwardConn.Close()
	}
	if r.cfg.KeepConnOpen && r.cfg.Conn != nil {
		_ = r.conn.SetReadDeadline(time.Time{})
	}
	return err
}

func cloneUDPAddr(a *net.UDPAddr) *net.UDPAddr {
	if a == nil {
		return nil
	}
	ipCopy := make(net.IP, len(a.IP))
	copy(ipCopy, a.IP)
	return &net.UDPAddr{
		IP:   ipCopy,
		Port: a.Port,
		Zone: a.Zone,
	}
}
