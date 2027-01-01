package relay

import (
	"errors"
	"fmt"
	"net"
	"slices"
	"sync"
	"sync/atomic"
	"time"
)

const (
	numRelayLegs              = 3
	defaultPartialFlushAge    = 4 * time.Millisecond
	defaultPingInterval       = 20 * time.Millisecond
	defaultTelemetryInterval  = 40 * time.Millisecond
	defaultTickInterval       = 1 * time.Millisecond
	defaultFECDecodeGrace     = 3 * time.Millisecond
	defaultMaxRxFECGroups     = 128
	defaultRxFECGroupTTL      = 250 * time.Millisecond
	udpSocketBufferBytes      = 2 << 20 // 2 MiB
	maxRecoveryLatencySamples = 100000
)

// DeliveryMeta describes how a payload was delivered to the upper SRTP layer.
type DeliveryMeta struct {
	Method          DeliveryMethod
	RecoveryLatency time.Duration
	FrameEnd        bool
	// CleanForRCTL is true ONLY for non-recovered original packets so Apple's
	// OWRD estimator is never poisoned by FEC or RTX recovery delays.
	CleanForRCTL bool
}

// DeliverFunc receives opaque SRTP/SRTCP payloads reconstructed bit-for-bit identically.
type DeliverFunc func(legID LegID, seq uint32, payload []byte, meta DeliveryMeta)

// SenderConfig configures SenderRelay.
type SenderConfig struct {
	SessionID         uint32
	Mode              RelayMode
	ListenAddr        string // Local UDP bind address (default "127.0.0.1:0")
	RemoteAddr        *net.UDPAddr
	NominalK          int           // Default 8
	MaxM              int           // Default 4
	PartialFlushDelay time.Duration // Default 4ms
	PingInterval      time.Duration // Default 20ms
	RTXConfig         RTXBufferConfig
	RCTLConfig        RCTLConfig
}

// SenderMetrics summarizes SenderRelay counters and dual-layer RCTL status.
type SenderMetrics struct {
	Sent              uint64
	ParitySent        uint64
	RTXSent           uint64
	NACKsReceived     uint64
	TelemetryReceived uint64
	PayloadBytesSent  uint64
	WireBytesSent     uint64
	OverheadPct       float64
	CurrentM          int
	PeakM             int
	CongestionEvents  uint64
	RCTL              RCTLSnapshot
}

type senderLeg struct {
	mu            sync.Mutex
	legID         LegID
	nextSeq       uint32
	groupID       uint16
	groupBaseSeq  uint32
	groupOpenedAt time.Time
	groupBuf      [][]byte
	rtxBuf        *RTXBuffer
}

// SenderRelay implements the Mac-side transparent UDP FEC/RTX relay sender.
// It forwards arbitrary opaque UDP payloads (SRTP/SRTCP) without inspecting or
// modifying a single payload byte.
type SenderRelay struct {
	cfg        SenderConfig
	conn       *net.UDPConn
	remoteAddr atomic.Pointer[net.UDPAddr]
	codec      *RSCodec
	rctl       *DualLayerRCTL
	legs       [numRelayLegs]*senderLeg

	sent              atomic.Uint64
	paritySent        atomic.Uint64
	rtxSent           atomic.Uint64
	nacksReceived     atomic.Uint64
	telemetryReceived atomic.Uint64
	payloadBytesSent  atomic.Uint64
	wireBytesSent     atomic.Uint64
	pingSeq           atomic.Uint32

	ingressMu    sync.Mutex
	ingressConns []*net.UDPConn

	stopCh chan struct{}
	closed atomic.Bool
	wg     sync.WaitGroup
}

// NewSenderRelay binds a real UDP socket and starts the background reverse-channel
// (NACK/Pong/Telemetry) and partial-group flush loops.
func NewSenderRelay(cfg SenderConfig) (*SenderRelay, error) {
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
	cfg.RCTLConfig.NominalK = cfg.NominalK
	cfg.RCTLConfig.MaxM = cfg.MaxM
	cfg.RCTLConfig.DisableFEC = cfg.Mode != ModePhase2FECRTX

	laddr, err := net.ResolveUDPAddr("udp", cfg.ListenAddr)
	if err != nil {
		return nil, err
	}
	conn, err := net.ListenUDP("udp", laddr)
	if err != nil {
		return nil, err
	}
	_ = conn.SetReadBuffer(udpSocketBufferBytes)
	_ = conn.SetWriteBuffer(udpSocketBufferBytes)

	s := &SenderRelay{
		cfg:    cfg,
		conn:   conn,
		codec:  NewRSCodec(),
		rctl:   NewDualLayerRCTL(cfg.RCTLConfig),
		stopCh: make(chan struct{}),
	}
	if cfg.RemoteAddr != nil {
		s.remoteAddr.Store(cloneUDPAddr(cfg.RemoteAddr))
	}
	for i := 0; i < numRelayLegs; i++ {
		s.legs[i] = &senderLeg{
			legID:    LegID(i),
			nextSeq:  1,
			groupBuf: make([][]byte, 0, cfg.NominalK),
			rtxBuf:   NewRTXBuffer(cfg.RTXConfig),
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

// SetRemoteAddr updates the destination UDP address of the outer tunnel.
func (s *SenderRelay) SetRemoteAddr(addr *net.UDPAddr) {
	if addr != nil {
		s.remoteAddr.Store(cloneUDPAddr(addr))
	}
}

// RCTL returns the sender's DualLayerRCTL instance for inspection or testing.
func (s *SenderRelay) RCTL() *DualLayerRCTL {
	return s.rctl
}

// StartIngressUDP binds a local UDP socket that transparently forwards any received
// opaque UDP datagrams into the relay under legID (used in live daemon mode).
func (s *SenderRelay) StartIngressUDP(legID LegID, listenAddr string) (*net.UDPAddr, error) {
	if int(legID) >= numRelayLegs {
		return nil, fmt.Errorf("relay: invalid legID %d", legID)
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

	s.ingressMu.Lock()
	s.ingressConns = append(s.ingressConns, uconn)
	s.ingressMu.Unlock()

	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		buf := make([]byte, 2048)
		for {
			n, _, err := uconn.ReadFromUDP(buf)
			if err != nil {
				if s.closed.Load() || errors.Is(err, net.ErrClosed) {
					return
				}
				continue
			}
			// Detect RTP Marker bit (byte 1, bit 7) as an advisory frame boundary when
			// forwarding live SRTP packets, without mutating any payload byte.
			frameEnd := n >= 12 && (buf[0]>>6) == 2 && (buf[1]&0x80) != 0
			_ = s.Send(legID, buf[:n], frameEnd)
		}
	}()
	return uconn.LocalAddr().(*net.UDPAddr), nil
}

// Send transmits an opaque UDP payload over the relay tunnel with zero buffering delay.
// Set frameEnd=true on the final packet of a video frame to flush partial FEC groups immediately.
func (s *SenderRelay) Send(legID LegID, payload []byte, frameEnd bool) error {
	if int(legID) >= numRelayLegs {
		return fmt.Errorf("relay: invalid legID %d", legID)
	}
	if len(payload) > MaxPayloadSize {
		return fmt.Errorf("%w: %d > %d", ErrPayloadTooLarge, len(payload), MaxPayloadSize)
	}
	remote := s.remoteAddr.Load()
	if remote == nil {
		return errors.New("relay: sender remote UDP address not configured")
	}

	if s.cfg.Mode == ModeRaw {
		n, err := s.conn.WriteToUDP(payload, remote)
		if err != nil {
			return err
		}
		s.sent.Add(1)
		s.payloadBytesSent.Add(uint64(len(payload)))
		s.wireBytesSent.Add(uint64(n))
		return nil
	}

	now := time.Now()
	leg := s.legs[legID]
	leg.mu.Lock()
	defer leg.mu.Unlock()

	k := s.cfg.NominalK
	m := 0
	if s.cfg.Mode == ModePhase2FECRTX {
		m = s.rctl.CurrentM()
	}

	// If FEC transitioned to m == 0 while a partial group was still buffered, drop the open group cleanly.
	if m == 0 && len(leg.groupBuf) > 0 {
		leg.groupBuf = leg.groupBuf[:0]
		leg.groupID++
	}

	seq := leg.nextSeq
	leg.nextSeq++

	var flags uint8
	if frameEnd {
		flags |= FlagFrameEnd
	}
	if m > 0 {
		flags |= FlagFECEnabled
	}
	if s.rctl.CongestionSignal() == CongestionActive {
		flags |= FlagCongestionECN
	}

	fecIdx := uint8(0)
	if m > 0 {
		fecIdx = uint8(len(leg.groupBuf))
	}

	hdr := Header{
		Magic:      ProtocolMagic,
		Version:    ProtocolVersion,
		Type:       TypeData,
		SessionID:  s.cfg.SessionID,
		LegID:      legID,
		Flags:      flags,
		OuterSeq:   seq,
		FECGroupID: leg.groupID,
		FECIdx:     fecIdx,
		FECK:       uint8(k),
		FECM:       uint8(m),
	}

	var wireBuf [HeaderSize + MaxPayloadSize]byte
	wire, err := AppendPacket(wireBuf[:0], hdr, payload)
	if err != nil {
		return err
	}
	n, err := s.conn.WriteToUDP(wire, remote)
	if err != nil {
		return err
	}

	s.sent.Add(1)
	s.payloadBytesSent.Add(uint64(len(payload)))
	s.wireBytesSent.Add(uint64(n))
	s.rctl.OnDataSent()

	leg.rtxBuf.Store(hdr, payload, now)

	if m > 0 {
		pktCopy := make([]byte, len(payload))
		copy(pktCopy, payload)
		if len(leg.groupBuf) == 0 {
			leg.groupBaseSeq = seq
			leg.groupOpenedAt = now
		}
		leg.groupBuf = append(leg.groupBuf, pktCopy)
		if len(leg.groupBuf) >= k || frameEnd {
			s.flushGroupLocked(leg, m, remote)
		}
	}
	return nil
}

// FlushAll immediately flushes any open partial FEC groups across all legs.
func (s *SenderRelay) FlushAll() {
	if s.cfg.Mode != ModePhase2FECRTX {
		return
	}
	remote := s.remoteAddr.Load()
	if remote == nil {
		return
	}
	for _, leg := range s.legs {
		leg.mu.Lock()
		if len(leg.groupBuf) > 0 {
			m := s.rctl.CurrentM()
			if m > 0 {
				s.flushGroupLocked(leg, m, remote)
			} else {
				leg.groupBuf = leg.groupBuf[:0]
				leg.groupID++
			}
		}
		leg.mu.Unlock()
	}
}

func (s *SenderRelay) flushGroupLocked(leg *senderLeg, nominalM int, remote *net.UDPAddr) {
	actualK := len(leg.groupBuf)
	if actualK == 0 || nominalM <= 0 {
		leg.groupBuf = leg.groupBuf[:0]
		return
	}
	actualM := nominalM
	// Scale parity proportionally for partial frame-tail groups (actualK < NominalK)
	// so short 1-4 packet tails stay protected without 200-400% parity waste.
	if actualK < s.cfg.NominalK {
		actualM = (nominalM*actualK + s.cfg.NominalK - 1) / s.cfg.NominalK
		if actualM < 1 {
			actualM = 1
		}
		if actualM > nominalM {
			actualM = nominalM
		}
	}

	parity, maxOrigLen, err := s.codec.EncodeGroup(leg.groupBuf, actualM)
	if err == nil && len(parity) > 0 {
		var flags uint8 = FlagFECEnabled
		if actualK < s.cfg.NominalK {
			flags |= FlagPartialFlush
		}
		var wireBuf [ParityHeaderSize + 2 + MaxPayloadSize]byte
		for pIdx, shard := range parity {
			hdr := Header{
				Magic:      ProtocolMagic,
				Version:    ProtocolVersion,
				Type:       TypeFECParity,
				SessionID:  s.cfg.SessionID,
				LegID:      leg.legID,
				Flags:      flags,
				OuterSeq:   leg.groupBaseSeq, // Authoritative group base data seq
				FECGroupID: leg.groupID,
				FECIdx:     uint8(pIdx),
				FECK:       uint8(actualK),
				FECM:       uint8(actualM),
				OrigLen:    uint16(maxOrigLen),
			}
			wire, err := AppendPacket(wireBuf[:0], hdr, shard)
			if err != nil {
				continue
			}
			if n, err := s.conn.WriteToUDP(wire, remote); err == nil {
				s.paritySent.Add(1)
				s.wireBytesSent.Add(uint64(n))
			}
		}
	}

	leg.groupBuf = leg.groupBuf[:0]
	leg.groupID++
}

func (s *SenderRelay) recvLoop() {
	defer s.wg.Done()
	buf := make([]byte, 2048)
	var wireBuf [HeaderSize + MaxPayloadSize]byte

	for {
		n, addr, err := s.conn.ReadFromUDP(buf)
		if err != nil {
			if s.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		if s.cfg.Mode == ModeRaw {
			continue
		}
		if s.remoteAddr.Load() == nil && addr != nil {
			s.remoteAddr.Store(cloneUDPAddr(addr))
		}
		hdr, payload, err := ParsePacket(buf[:n])
		if err != nil {
			continue
		}
		if s.cfg.SessionID != 0 && hdr.SessionID != s.cfg.SessionID {
			continue
		}
		now := time.Now()

		switch hdr.Type {
		case TypeNACK:
			s.nacksReceived.Add(1)
			if int(hdr.LegID) >= numRelayLegs {
				continue
			}
			blocks, err := ParseNACKPayload(payload)
			if err != nil {
				continue
			}
			seqs := ExpandNACKBlocks(blocks)
			leg := s.legs[hdr.LegID]
			rtt := s.rctl.RTT()
			remote := s.remoteAddr.Load()
			if remote == nil {
				remote = addr
			}
			for _, seq := range seqs {
				rtxHdr, rtxPayload, ok := leg.rtxBuf.LookupForRTX(seq, now, rtt)
				if !ok {
					continue
				}
				wire, err := AppendPacket(wireBuf[:0], rtxHdr, rtxPayload)
				if err != nil {
					continue
				}
				if wn, err := s.conn.WriteToUDP(wire, remote); err == nil {
					s.rtxSent.Add(1)
					s.wireBytesSent.Add(uint64(wn))
					s.rctl.OnRTXSent()
				}
			}

		case TypeControlPong:
			pong, err := ParsePongPayload(payload)
			if err != nil {
				continue
			}
			rtt := time.Duration(now.UnixNano() - pong.SendTimeNS)
			if rtt > 0 && rtt < 5*time.Second {
				s.rctl.OnRTT(rtt)
			}

		case TypeTelemetry:
			rep, err := ParseTelemetryPayload(payload)
			if err != nil {
				continue
			}
			s.telemetryReceived.Add(1)
			s.rctl.ApplyRemoteTelemetry(rep, now)
		}
	}
}

func (s *SenderRelay) tickLoop() {
	defer s.wg.Done()
	ticker := time.NewTicker(defaultTickInterval)
	defer ticker.Stop()

	var lastPing time.Time
	var pingWire [HeaderSize + pingPayloadSize]byte
	var pingBody [pingPayloadSize]byte

	for {
		select {
		case <-s.stopCh:
			return
		case now := <-ticker.C:
			if s.cfg.Mode == ModeRaw {
				continue
			}
			remote := s.remoteAddr.Load()
			if remote == nil {
				continue
			}

			// 1. Flush stale partial FEC groups so sparse frames/audio never stall.
			if s.cfg.Mode == ModePhase2FECRTX {
				m := s.rctl.CurrentM()
				for _, leg := range s.legs {
					leg.mu.Lock()
					if len(leg.groupBuf) > 0 && now.Sub(leg.groupOpenedAt) >= s.cfg.PartialFlushDelay {
						if m > 0 {
							s.flushGroupLocked(leg, m, remote)
						} else {
							leg.groupBuf = leg.groupBuf[:0]
							leg.groupID++
						}
					}
					leg.mu.Unlock()
				}
			}

			// 2. Send clean forward timing probe (ControlPing) for physical OWRD & RTT.
			if lastPing.IsZero() || now.Sub(lastPing) >= s.cfg.PingInterval {
				lastPing = now
				pSeq := s.pingSeq.Add(1)
				body := AppendPingPayload(pingBody[:0], ControlPing{
					SendTimeNS: now.UnixNano(),
					ProbeSeq:   pSeq,
					RTTUS:      uint32(max(int64(0), s.rctl.RTT().Microseconds())),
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
					if wn, err := s.conn.WriteToUDP(wire, remote); err == nil {
						s.wireBytesSent.Add(uint64(wn))
					}
				}
			}
		}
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
		ParitySent:        s.paritySent.Load(),
		RTXSent:           s.rtxSent.Load(),
		NACKsReceived:     s.nacksReceived.Load(),
		TelemetryReceived: s.telemetryReceived.Load(),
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
func (s *SenderRelay) Close() error {
	if s.closed.Swap(true) {
		return nil
	}
	close(s.stopCh)
	err := s.conn.Close()

	s.ingressMu.Lock()
	for _, c := range s.ingressConns {
		_ = c.Close()
	}
	s.ingressConns = nil
	s.ingressMu.Unlock()

	s.wg.Wait()
	return err
}

// ReceiverConfig configures ReceiverRelay.
type ReceiverConfig struct {
	SessionID         uint32
	Mode              RelayMode
	ListenAddr        string // Local UDP bind address (default "127.0.0.1:0")
	SenderAddr        *net.UDPAddr
	TelemetryInterval time.Duration // Default 40ms
	GapConfig         GapDetectorConfig
	RCTLConfig        RCTLConfig
	OnDeliver         DeliverFunc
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
	RecoveryLatencySamples []time.Duration
	P50RecoveryLatency     time.Duration
	P99RecoveryLatency     time.Duration
	CongestionEvents       uint64
	RCTL                   RCTLSnapshot
}

type rxFECGroup struct {
	groupID        uint16
	baseSeq        uint32
	hasBaseSeq     bool
	k              uint8
	m              uint8
	kAuthoritative bool
	maxOrigLen     int
	data           [MaxDataShards][]byte
	parity         [MaxParityShards][]byte
	dataCount      int
	parityCount    int
	createdAt      time.Time
	readyAt        time.Time // First moment dataCount+parityCount >= k (allows brief jitter grace before RS decode)
	decoded        bool
}

type receiverLeg struct {
	mu        sync.Mutex
	legID     LegID
	dedup     *DedupWindow
	gap       *GapDetector
	fecGroups map[uint16]*rxFECGroup
}

// ReceiverRelay implements the client-side transparent UDP FEC/RTX receiver.
// It guarantees at-most-once delivery via a 4096-packet DedupWindow and keeps
// FEC/RTX recovery delays completely isolated from Apple RCTL's CleanOWRD.
type ReceiverRelay struct {
	cfg         ReceiverConfig
	conn        *net.UDPConn
	forwardConn *net.UDPConn
	senderAddr  atomic.Pointer[net.UDPAddr]
	codec       *RSCodec
	rctl        *DualLayerRCTL
	legs        [numRelayLegs]*receiverLeg

	delivered         atomic.Uint64
	deliveredOriginal atomic.Uint64
	duplicatesBlocked atomic.Uint64
	fecRecovered      atomic.Uint64
	rtxRecovered      atomic.Uint64
	unrecovered       atomic.Uint64
	nacksSent         atomic.Uint64
	telemetrySent     atomic.Uint64

	sampleMu         sync.Mutex
	recoverySamples  []time.Duration
	lastCongState    atomic.Uint32

	stopCh chan struct{}
	closed atomic.Bool
	wg     sync.WaitGroup
}

// NewReceiverRelay binds a real UDP socket and starts the packet receiver and
// NACK/Telemetry control loops.
func NewReceiverRelay(cfg ReceiverConfig) (*ReceiverRelay, error) {
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = "127.0.0.1:0"
	}
	if cfg.TelemetryInterval <= 0 {
		cfg.TelemetryInterval = defaultTelemetryInterval
	}
	cfg.RCTLConfig.DisableFEC = cfg.Mode != ModePhase2FECRTX

	laddr, err := net.ResolveUDPAddr("udp", cfg.ListenAddr)
	if err != nil {
		return nil, err
	}
	conn, err := net.ListenUDP("udp", laddr)
	if err != nil {
		return nil, err
	}
	_ = conn.SetReadBuffer(udpSocketBufferBytes)
	_ = conn.SetWriteBuffer(udpSocketBufferBytes)

	var fwdConn *net.UDPConn
	if cfg.ForwardToAddr != nil {
		fwdConn, err = net.DialUDP("udp", nil, cfg.ForwardToAddr)
		if err != nil {
			_ = conn.Close()
			return nil, err
		}
		_ = fwdConn.SetWriteBuffer(udpSocketBufferBytes)
	}

	r := &ReceiverRelay{
		cfg:         cfg,
		conn:        conn,
		forwardConn: fwdConn,
		codec:       NewRSCodec(),
		rctl:        NewDualLayerRCTL(cfg.RCTLConfig),
		stopCh:      make(chan struct{}),
	}
	if cfg.SenderAddr != nil {
		r.senderAddr.Store(cloneUDPAddr(cfg.SenderAddr))
	}
	for i := 0; i < numRelayLegs; i++ {
		r.legs[i] = &receiverLeg{
			legID:     LegID(i),
			dedup:     NewDedupWindow(),
			gap:       NewGapDetector(cfg.GapConfig),
			fecGroups: make(map[uint16]*rxFECGroup),
		}
	}

	r.wg.Add(2)
	go r.recvLoop()
	go r.tickLoop()
	return r, nil
}

// LocalAddr returns the bound UDP address of ReceiverRelay.
func (r *ReceiverRelay) LocalAddr() *net.UDPAddr {
	return r.conn.LocalAddr().(*net.UDPAddr)
}

// RCTL returns the receiver's DualLayerRCTL controller for inspection.
func (r *ReceiverRelay) RCTL() *DualLayerRCTL {
	return r.rctl
}

// Drain expires any remaining pending gaps (typically called after stream end
// and network drain delay) so unrecovered counts are finalized.
func (r *ReceiverRelay) Drain() {
	now := time.Now()
	for _, leg := range r.legs {
		if expired := leg.gap.DrainRemaining(); expired > 0 {
			r.unrecovered.Add(uint64(expired))
			r.rctl.OnUnrecoveredLoss(expired, now)
		}
	}
}

func (r *ReceiverRelay) recvLoop() {
	defer r.wg.Done()
	buf := make([]byte, 2048)
	var pongWire [HeaderSize + pongPayloadSize]byte
	var pongBody [pongPayloadSize]byte

	for {
		n, addr, err := r.conn.ReadFromUDP(buf)
		if err != nil {
			if r.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		now := time.Now()

		if r.cfg.Mode == ModeRaw {
			pkt := make([]byte, n)
			copy(pkt, buf[:n])
			r.delivered.Add(1)
			r.deliveredOriginal.Add(1)
			r.emitDelivery(LegVideo1, 0, pkt, DeliveryMeta{
				Method:       DeliveredOriginal,
				CleanForRCTL: true,
			})
			continue
		}

		if r.senderAddr.Load() == nil && addr != nil {
			r.senderAddr.Store(cloneUDPAddr(addr))
		}

		hdr, payload, err := ParsePacket(buf[:n])
		if err != nil {
			continue
		}
		if r.cfg.SessionID != 0 && hdr.SessionID != r.cfg.SessionID {
			continue
		}

		switch hdr.Type {
		case TypeControlPing:
			ping, err := ParsePingPayload(payload)
			if err != nil {
				continue
			}
			r.rctl.OnPhysicalTimingProbe(ping.SendTimeNS, now.UnixNano(), now)
			if ping.RTTUS > 0 {
				r.rctl.OnRTT(time.Duration(ping.RTTUS) * time.Microsecond)
			}
			// Immediately echo ControlPong back to sender for RTT estimation.
			replyAddr := r.senderAddr.Load()
			if replyAddr == nil {
				replyAddr = addr
			}
			if replyAddr != nil {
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
					_, _ = r.conn.WriteToUDP(wire, replyAddr)
				}
			}

		case TypeData:
			if int(hdr.LegID) >= numRelayLegs {
				continue
			}
			r.handleDataPacket(r.legs[hdr.LegID], hdr, payload, now, false)

		case TypeRTX:
			if int(hdr.LegID) >= numRelayLegs {
				continue
			}
			r.handleDataPacket(r.legs[hdr.LegID], hdr, payload, now, true)

		case TypeFECParity:
			if int(hdr.LegID) >= numRelayLegs {
				continue
			}
			r.handleParityPacket(r.legs[hdr.LegID], hdr, payload, now)
		}
	}
}

type pendingDelivery struct {
	seq     uint32
	payload []byte
	meta    DeliveryMeta
}

func (r *ReceiverRelay) handleDataPacket(leg *receiverLeg, hdr Header, rawPayload []byte, now time.Time, isRTX bool) {
	pktCopy := make([]byte, len(rawPayload))
	copy(pktCopy, rawPayload)

	var toDeliver []pendingDelivery

	if !isRTX {
		// Original physical transmission: update physical loss tracker and gap detector.
		r.rctl.OnOriginalPacket(hdr.OuterSeq, now)
		leg.gap.OnOriginalSeq(hdr.OuterSeq, now, hdr.FECM > 0, leg.dedup.HasSeen)

		if leg.dedup.TryAccept(hdr.OuterSeq) {
			r.delivered.Add(1)
			r.deliveredOriginal.Add(1)
			toDeliver = append(toDeliver, pendingDelivery{
				seq:     hdr.OuterSeq,
				payload: pktCopy,
				meta: DeliveryMeta{
					Method:       DeliveredOriginal,
					FrameEnd:     hdr.Flags&FlagFrameEnd != 0,
					CleanForRCTL: true,
				},
			})
		} else {
			r.duplicatesBlocked.Add(1)
		}
	} else {
		// RTX retransmission: never counted as clean physical arrival and never fed to CleanOWRD.
		detectedAt, wasMissing := leg.gap.MarkReceived(hdr.OuterSeq)
		var recLat time.Duration
		if wasMissing && !detectedAt.IsZero() {
			recLat = now.Sub(detectedAt)
		}
		if leg.dedup.TryAccept(hdr.OuterSeq) {
			r.delivered.Add(1)
			r.rtxRecovered.Add(1)
			r.recordRecoveryLatency(recLat)
			r.rctl.OnRecoveredPacket(DeliveredRTX, recLat, now)
			toDeliver = append(toDeliver, pendingDelivery{
				seq:     hdr.OuterSeq,
				payload: pktCopy,
				meta: DeliveryMeta{
					Method:          DeliveredRTX,
					RecoveryLatency: recLat,
					FrameEnd:        hdr.Flags&FlagFrameEnd != 0,
					CleanForRCTL:    false,
				},
			})
		} else {
			r.duplicatesBlocked.Add(1)
		}
	}

	// Feed both original and RTX-recovered packets into the FEC group table so a single
	// RTX arrival can unlock RS recovery of other missing packets in the same group.
	if hdr.FECM > 0 && hdr.FECK > 0 && hdr.FECK <= MaxDataShards && hdr.FECIdx < MaxDataShards {
		leg.mu.Lock()
		grp := leg.getOrCreateGroupLocked(hdr.FECGroupID, now)
		if !grp.hasBaseSeq {
			grp.baseSeq = hdr.OuterSeq - uint32(hdr.FECIdx)
			grp.hasBaseSeq = true
		}
		if !grp.kAuthoritative {
			grp.k = hdr.FECK
			grp.m = hdr.FECM
		}
		if grp.data[hdr.FECIdx] == nil {
			grp.data[hdr.FECIdx] = pktCopy
			grp.dataCount++
		}
		if len(pktCopy) > grp.maxOrigLen && !grp.kAuthoritative {
			grp.maxOrigLen = len(pktCopy)
		}
		recovered := r.attemptFECDecodeLocked(leg, grp, now, false)
		leg.mu.Unlock()
		toDeliver = append(toDeliver, recovered...)
	}

	for _, d := range toDeliver {
		r.emitDelivery(leg.legID, d.seq, d.payload, d.meta)
	}
}

func (r *ReceiverRelay) handleParityPacket(leg *receiverLeg, hdr Header, rawParity []byte, now time.Time) {
	if hdr.FECK < 1 || hdr.FECK > MaxDataShards || hdr.FECM < 1 || hdr.FECM > MaxParityShards || hdr.FECIdx >= hdr.FECM {
		return
	}
	shardCopy := make([]byte, len(rawParity))
	copy(shardCopy, rawParity)

	leg.mu.Lock()
	grp := leg.getOrCreateGroupLocked(hdr.FECGroupID, now)
	// Parity packet carries authoritative actualK, actualM, groupBaseSeq, and maxOrigLen.
	grp.baseSeq = hdr.OuterSeq
	grp.hasBaseSeq = true
	grp.k = hdr.FECK
	grp.m = hdr.FECM
	grp.kAuthoritative = true
	grp.maxOrigLen = int(hdr.OrigLen)
	if grp.parity[hdr.FECIdx] == nil {
		grp.parity[hdr.FECIdx] = shardCopy
		grp.parityCount++
	}
	recovered := r.attemptFECDecodeLocked(leg, grp, now, false)
	leg.mu.Unlock()

	for _, d := range recovered {
		r.emitDelivery(leg.legID, d.seq, d.payload, d.meta)
	}
}

func (leg *receiverLeg) getOrCreateGroupLocked(groupID uint16, now time.Time) *rxFECGroup {
	grp, ok := leg.fecGroups[groupID]
	if !ok {
		grp = &rxFECGroup{
			groupID:   groupID,
			createdAt: now,
		}
		leg.fecGroups[groupID] = grp
	}
	return grp
}

func (r *ReceiverRelay) attemptFECDecodeLocked(leg *receiverLeg, grp *rxFECGroup, now time.Time, force bool) []pendingDelivery {
	if grp.decoded || !grp.hasBaseSeq || !grp.kAuthoritative {
		return nil
	}
	k := int(grp.k)
	m := int(grp.m)
	if k < 1 || k > MaxDataShards || m < 1 || m > MaxParityShards {
		return nil
	}

	presentData := 0
	for j := 0; j < k; j++ {
		if grp.data[j] != nil {
			presentData++
		}
	}
	if presentData == k {
		grp.decoded = true
		return nil
	}
	if presentData+grp.parityCount < k {
		return nil
	}

	// Brief reorder grace (3ms) prevents jitter-reordered original packets from triggering
	// unnecessary RS decodes before the delayed original arrives, keeping CleanForRCTL intact
	// while still finishing well ahead of GapDetector's 6ms FECWaitGrace NACK timer.
	if !force {
		if grp.readyAt.IsZero() {
			grp.readyAt = now
		}
		if now.Sub(grp.readyAt) < defaultFECDecodeGrace {
			return nil
		}
	}

	complete, recoveredIdx, err := r.codec.DecodeGroup(k, m, grp.data[:k], grp.parity[:m], grp.maxOrigLen)
	if err != nil {
		return nil
	}
	grp.decoded = true

	deliveries := make([]pendingDelivery, 0, len(recoveredIdx))
	for _, idx := range recoveredIdx {
		seq := grp.baseSeq + uint32(idx)
		recPayload := complete[idx]
		grp.data[idx] = recPayload
		grp.dataCount++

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
			deliveries = append(deliveries, pendingDelivery{
				seq:     seq,
				payload: recPayload,
				meta: DeliveryMeta{
					Method:          DeliveredFEC,
					RecoveryLatency: recLat,
					CleanForRCTL:    false,
				},
			})
		} else {
			r.duplicatesBlocked.Add(1)
		}
	}
	return deliveries
}

func (r *ReceiverRelay) emitDelivery(legID LegID, seq uint32, payload []byte, meta DeliveryMeta) {
	if r.forwardConn != nil {
		_, _ = r.forwardConn.Write(payload)
	}
	if r.cfg.OnDeliver != nil {
		r.cfg.OnDeliver(legID, seq, payload, meta)
	}
}

func (r *ReceiverRelay) recordRecoveryLatency(d time.Duration) {
	if d < 0 {
		d = 0
	}
	r.sampleMu.Lock()
	if len(r.recoverySamples) < maxRecoveryLatencySamples {
		r.recoverySamples = append(r.recoverySamples, d)
	}
	r.sampleMu.Unlock()
}

func (r *ReceiverRelay) tickLoop() {
	defer r.wg.Done()
	ticker := time.NewTicker(defaultTickInterval)
	defer ticker.Stop()

	var lastTelemetry time.Time
	var nackWire [HeaderSize + MaxPayloadSize]byte
	var nackBody [MaxPayloadSize]byte
	var telWire [HeaderSize + telemetryWireSize]byte
	var telBody [telemetryWireSize]byte

	for {
		select {
		case <-r.stopCh:
			return
		case now := <-ticker.C:
			if r.cfg.Mode == ModeRaw {
				continue
			}
			sender := r.senderAddr.Load()
			rtt := r.rctl.RTT()

			// 1. Run ready FEC group decodes (past 3ms reorder grace) BEFORE polling NACKs
			// so FEC recoveries cancel pending gaps before any NACK is emitted.
			for _, leg := range r.legs {
				var fecDeliveries []pendingDelivery
				leg.mu.Lock()
				for id, g := range leg.fecGroups {
					if !g.decoded && !g.readyAt.IsZero() && now.Sub(g.readyAt) >= defaultFECDecodeGrace {
						if rec := r.attemptFECDecodeLocked(leg, g, now, true); len(rec) > 0 {
							fecDeliveries = append(fecDeliveries, rec...)
						}
					}
					if len(leg.fecGroups) > defaultMaxRxFECGroups {
						age := now.Sub(g.createdAt)
						if (g.decoded && age > 50*time.Millisecond) || age > defaultRxFECGroupTTL {
							delete(leg.fecGroups, id)
						}
					}
				}
				leg.mu.Unlock()
				for _, d := range fecDeliveries {
					r.emitDelivery(leg.legID, d.seq, d.payload, d.meta)
				}

				blocks, expired := leg.gap.PollNACKs(now, rtt)
				if expired > 0 {
					r.unrecovered.Add(uint64(expired))
					r.rctl.OnUnrecoveredLoss(expired, now)
				}
				if len(blocks) > 0 && sender != nil {
					body := AppendNACKPayload(nackBody[:0], blocks)
					hdr := Header{
						Magic:     ProtocolMagic,
						Version:   ProtocolVersion,
						Type:      TypeNACK,
						SessionID: r.cfg.SessionID,
						LegID:     leg.legID,
					}
					if wire, err := AppendPacket(nackWire[:0], hdr, body); err == nil {
						if _, err := r.conn.WriteToUDP(wire, sender); err == nil {
							r.nacksSent.Add(1)
						}
					}
				}
			}

			// 2. Send TelemetryReport periodically or immediately on congestion transitions.
			congNow := uint32(r.rctl.CongestionSignal())
			prevCong := r.lastCongState.Swap(congNow)
			if sender != nil && (congNow != prevCong || lastTelemetry.IsZero() || now.Sub(lastTelemetry) >= r.cfg.TelemetryInterval) {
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
					if _, err := r.conn.WriteToUDP(wire, sender); err == nil {
						r.telemetrySent.Add(1)
					}
				}
			}
		}
	}
}

// Metrics returns a snapshot of ReceiverRelay counters, recovery percentiles, and RCTL state.
func (r *ReceiverRelay) Metrics() ReceiverMetrics {
	r.sampleMu.Lock()
	samples := make([]time.Duration, len(r.recoverySamples))
	copy(samples, r.recoverySamples)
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
		RecoveryLatencySamples: samples,
		P50RecoveryLatency:     p50,
		P99RecoveryLatency:     p99,
		CongestionEvents:       snap.CongestionEvents,
		RCTL:                   snap,
	}
}

// Close stops background loops and closes ReceiverRelay UDP sockets.
func (r *ReceiverRelay) Close() error {
	if r.closed.Swap(true) {
		return nil
	}
	close(r.stopCh)
	err := r.conn.Close()
	if r.forwardConn != nil {
		_ = r.forwardConn.Close()
	}
	r.wg.Wait()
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
