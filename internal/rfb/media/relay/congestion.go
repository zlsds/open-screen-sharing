package relay

import (
	"math"
	"sync"
	"sync/atomic"
	"time"
)

// CongestionState represents the physical queuing congestion level exposed to
// both the FEC allocator and Apple's upper RCTL rate controller.
type CongestionState uint8

const (
	CongestionNone     CongestionState = 0
	CongestionElevated CongestionState = 1
	CongestionActive   CongestionState = 2
)

func (c CongestionState) String() string {
	switch c {
	case CongestionNone:
		return "None"
	case CongestionElevated:
		return "Elevated"
	case CongestionActive:
		return "Active"
	default:
		return "Unknown"
	}
}

// DeliveryMethod classifies how a packet reached the upper SRTP layer.
type DeliveryMethod uint8

const (
	DeliveredOriginal DeliveryMethod = iota
	DeliveredFEC
	DeliveredRTX
)

func (m DeliveryMethod) String() string {
	switch m {
	case DeliveredOriginal:
		return "Original"
	case DeliveredFEC:
		return "FEC"
	case DeliveredRTX:
		return "RTX"
	default:
		return "Unknown"
	}
}

// PhysicalMetrics captures raw outer-tunnel link health before FEC/RTX masking.
type PhysicalMetrics struct {
	RawLossRate     float64
	BurstLengthMax  int
	BurstLengthAvg  float64
	FECRecoveryRate float64
	RTXRate         float64
	PhysicalOWRD    time.Duration
	RTT             time.Duration
	RawExpected     uint64
	RawLost         uint64
}

// LogicalMetrics captures the clean upper-stream metrics visible to Apple RCTL.
// Crucially, CleanOWRD only incorporates clean non-recovered original arrivals
// and forward timing probes so FEC/RTX recovery delays never poison Apple OWRD.
type LogicalMetrics struct {
	UnrecoveredLossRate      float64
	CleanOWRD                time.Duration
	CongestionSignal         CongestionState
	RecommendedBitrateScale  float64
	RecoveredSamplesExcluded uint64
}

// RCTLSnapshot is a consistent point-in-time view of the dual-layer controller.
type RCTLSnapshot struct {
	Physical         PhysicalMetrics
	Logical          LogicalMetrics
	NominalK         int
	CurrentM         int
	PeakM            int
	CongestionEvents uint64
	FECBackoffCount  uint64
	RouteStepResets  uint64
	Action           string
}

// RCTLConfig tunes the dual-layer RCTL and dynamic FEC policy.
type RCTLConfig struct {
	DisableFEC             bool          // True in Phase 1 (RTX-only) mode
	NominalK               int           // Default 8
	MaxM                   int           // Default 4 (supports up to MaxParityShards=8)
	ElevatedQueueThreshold time.Duration // Default 16ms
	ActiveQueueThreshold   time.Duration // Default 30ms (requires loss > ActiveLossThreshold)
	SevereQueueThreshold   time.Duration // Default 50ms (triggers active congestion regardless of loss)
	ActiveLossThreshold    float64       // Default 0.06 (6%)
	ClearQueueThreshold    time.Duration // Default 10ms
	ElevatedSustain        time.Duration // Default 80ms
	ActiveSustain          time.Duration // Default 120ms
	ClearSustain           time.Duration // Default 250ms
	RampDownHold           time.Duration // Default 400ms
	RouteStepSustain       time.Duration // Default 350ms
}

const (
	routeStepMinOWD      = 20 * time.Millisecond
	routeStepMinDelta    = 42 * time.Millisecond
	routeStepMaxLoss     = 0.025
	routeStepMinRatio    = 1.4
	routeStepMaxRatio    = 2.55
	defaultRouteStepHold = 350 * time.Millisecond
)

func defaultRCTLConfig(cfg RCTLConfig) RCTLConfig {
	if cfg.NominalK <= 0 || cfg.NominalK > MaxDataShards {
		cfg.NominalK = 8
	}
	if cfg.MaxM <= 0 || cfg.MaxM > MaxParityShards {
		cfg.MaxM = 4
	}
	if cfg.ElevatedQueueThreshold <= 0 {
		cfg.ElevatedQueueThreshold = 16 * time.Millisecond
	}
	if cfg.ActiveQueueThreshold <= 0 {
		cfg.ActiveQueueThreshold = 30 * time.Millisecond
	}
	if cfg.SevereQueueThreshold <= 0 {
		cfg.SevereQueueThreshold = 50 * time.Millisecond
	}
	if cfg.SevereQueueThreshold < cfg.ActiveQueueThreshold {
		cfg.SevereQueueThreshold = cfg.ActiveQueueThreshold
	}
	if cfg.ActiveLossThreshold <= 0 {
		cfg.ActiveLossThreshold = 0.06
	}
	if cfg.ClearQueueThreshold <= 0 {
		cfg.ClearQueueThreshold = 10 * time.Millisecond
	}
	if cfg.ElevatedSustain <= 0 {
		cfg.ElevatedSustain = 80 * time.Millisecond
	}
	if cfg.ActiveSustain <= 0 {
		cfg.ActiveSustain = 120 * time.Millisecond
	}
	if cfg.ClearSustain <= 0 {
		cfg.ClearSustain = 250 * time.Millisecond
	}
	if cfg.RampDownHold <= 0 {
		cfg.RampDownHold = 400 * time.Millisecond
	}
	if cfg.RouteStepSustain <= 0 {
		cfg.RouteStepSustain = defaultRouteStepHold
	}
	return cfg
}

const (
	owrdWindowBuckets  = 3
	owrdBucketDuration = 10 * time.Second
	owrdWindowSpan     = owrdWindowBuckets * owrdBucketDuration // 30s sliding window
)

type owrdMinBucket struct {
	start    time.Time
	minOWDMS float64
	hasVal   bool
}

// owrdTracker estimates one-way relative queuing delay (OWRD) from clean,
// non-recovered forward timing samples without requiring synchronized clocks.
// A 30-second sliding-window minimum refreshes baseMinMS periodically so
// long-session crystal clock drift never produces permanent false OWRD.
type owrdTracker struct {
	started    bool
	baseMinMS  float64
	buckets    [owrdWindowBuckets]owrdMinBucket
	bucketIdx  int
	shortEMA   float64
	longEMA    float64
	currentMS  float64
	sampleCnt  uint64
	lastSample time.Time
}

func (o *owrdTracker) observeWithRawQueue(sendTimeNS, recvTimeNS int64, now time.Time) (time.Duration, time.Duration) {
	rawOWDMS := float64(recvTimeNS-sendTimeNS) / 1e6
	if math.IsNaN(rawOWDMS) || math.IsInf(rawOWDMS, 0) {
		return time.Duration(o.currentMS * float64(time.Millisecond)), 0
	}
	if !o.started {
		o.started = true
		o.baseMinMS = rawOWDMS
		o.bucketIdx = 0
		o.buckets = [owrdWindowBuckets]owrdMinBucket{}
		o.buckets[0] = owrdMinBucket{
			start:    now,
			minOWDMS: rawOWDMS,
			hasVal:   true,
		}
		o.shortEMA = 0
		o.longEMA = 0
		o.currentMS = 0
		o.sampleCnt = 1
		o.lastSample = now
		return 0, 0
	}

	// Maintain a 30s sliding window (3 x 10s buckets) of minimum raw OWD so
	// sustained clock drift refreshes the baseline without hiding real multi-second
	// congestion spikes.
	cur := &o.buckets[o.bucketIdx]
	if !cur.hasVal || now.Sub(cur.start) >= owrdBucketDuration {
		o.bucketIdx = (o.bucketIdx + 1) % owrdWindowBuckets
		o.buckets[o.bucketIdx] = owrdMinBucket{
			start:    now,
			minOWDMS: rawOWDMS,
			hasVal:   true,
		}
		windowMin := rawOWDMS
		for i := range o.buckets {
			b := &o.buckets[i]
			if !b.hasVal {
				continue
			}
			if now.Sub(b.start) > owrdWindowSpan {
				b.hasVal = false
				continue
			}
			if b.minOWDMS < windowMin {
				windowMin = b.minOWDMS
			}
		}
		o.baseMinMS = windowMin
	} else {
		if rawOWDMS < cur.minOWDMS {
			cur.minOWDMS = rawOWDMS
		}
		if rawOWDMS < o.baseMinMS {
			o.baseMinMS = rawOWDMS
		} else if o.sampleCnt > 200 && rawOWDMS-o.baseMinMS < 2.0 {
			o.baseMinMS = 0.999*o.baseMinMS + 0.001*rawOWDMS
		}
	}
	queueMS := rawOWDMS - o.baseMinMS
	if queueMS < 0 {
		queueMS = 0
	}
	// Apple-style dual EMA (matching AVConference's slow long baseline so sustained
	// queuing stays visible throughout prolonged congestion episodes).
	o.shortEMA = 0.80*o.shortEMA + 0.20*queueMS
	o.longEMA = 0.9995*o.longEMA + 0.0005*queueMS
	if o.shortEMA < o.longEMA {
		o.longEMA = o.shortEMA
	}
	owrd := o.shortEMA - o.longEMA
	if owrd < 0 {
		owrd = 0
	}
	o.currentMS = owrd
	o.sampleCnt++
	o.lastSample = now
	return time.Duration(o.currentMS * float64(time.Millisecond)), time.Duration(queueMS * float64(time.Millisecond))
}

// shiftBaseline advances the minimum propagation delay baseline after a
// confirmed symmetric path/route step without leaving residual queuing delay.
func (o *owrdTracker) shiftBaseline(step time.Duration, now time.Time) {
	if !o.started || step <= 0 {
		return
	}
	o.baseMinMS += float64(step) / float64(time.Millisecond)
	o.bucketIdx = 0
	o.buckets = [owrdWindowBuckets]owrdMinBucket{}
	o.buckets[0] = owrdMinBucket{
		start:    now,
		minOWDMS: o.baseMinMS,
		hasVal:   true,
	}
	o.shortEMA = 0
	o.longEMA = 0
	o.currentMS = 0
	o.lastSample = now
}

func (o *owrdTracker) value() time.Duration {
	return time.Duration(o.currentMS * float64(time.Millisecond))
}

const (
	physTrackRingSize  = 512
	physReorderSlack   = 12
	physWindowOutcomes = 384
	physBurstEpochPkts = 250
)

// physicalLossTracker tracks raw physical packet delivery and burst length
// strictly on original TypeData arrivals, staying immune to FEC/RTX masking
// and tolerating moderate packet reordering (up to physReorderSlack packets).
type physicalLossTracker struct {
	started    bool
	highestSeq uint32
	evalCursor uint32

	seenSeq [physTrackRingSize]uint32
	seenSet [physTrackRingSize]bool

	outcomes     [physWindowOutcomes]bool // true = lost, false = received
	outcomeIdx   int
	outcomeCount int
	windowLost   int

	totalExpected uint64
	totalLost     uint64

	curBurst       int
	epochPkts      int
	curEpochMaxB   int
	prevEpochMaxB  int
	burstAvg       float64
	burstEventCnt  uint64
}

func (p *physicalLossTracker) onOriginalSeq(seq uint32) {
	if !p.started {
		p.started = true
		p.highestSeq = seq
		p.evalCursor = seq
		p.markSeen(seq)
		return
	}
	p.markSeen(seq)
	diff := int32(seq - p.highestSeq)
	if diff <= 0 {
		return
	}
	if diff > physTrackRingSize/2 {
		// Huge sequence jump: reset evaluation window safely.
		p.highestSeq = seq
		p.evalCursor = seq
		clear(p.seenSet[:])
		p.markSeen(seq)
		return
	}
	p.highestSeq = seq
	// Finalize any sequences at least physReorderSlack behind highestSeq.
	for int32(p.highestSeq-p.evalCursor) >= physReorderSlack {
		p.finalize(p.evalCursor)
		p.evalCursor++
	}
}

func (p *physicalLossTracker) markSeen(seq uint32) {
	idx := seq & (physTrackRingSize - 1)
	p.seenSeq[idx] = seq
	p.seenSet[idx] = true
}

func (p *physicalLossTracker) wasSeen(seq uint32) bool {
	idx := seq & (physTrackRingSize - 1)
	return p.seenSet[idx] && p.seenSeq[idx] == seq
}

func (p *physicalLossTracker) finalize(seq uint32) {
	lost := !p.wasSeen(seq)
	// Clear slot once finalized.
	idx := seq & (physTrackRingSize - 1)
	if p.seenSeq[idx] == seq {
		p.seenSet[idx] = false
	}

	p.totalExpected++
	if lost {
		p.totalLost++
	}

	if p.outcomeCount == physWindowOutcomes {
		if p.outcomes[p.outcomeIdx] {
			p.windowLost--
		}
	} else {
		p.outcomeCount++
	}
	p.outcomes[p.outcomeIdx] = lost
	if lost {
		p.windowLost++
	}
	p.outcomeIdx = (p.outcomeIdx + 1) % physWindowOutcomes

	p.epochPkts++
	if lost {
		p.curBurst++
		if p.curBurst > p.curEpochMaxB {
			p.curEpochMaxB = p.curBurst
		}
	} else if p.curBurst > 0 {
		if p.burstEventCnt == 0 {
			p.burstAvg = float64(p.curBurst)
		} else {
			p.burstAvg = 0.8*p.burstAvg + 0.2*float64(p.curBurst)
		}
		p.burstEventCnt++
		p.curBurst = 0
	}

	if p.epochPkts >= physBurstEpochPkts {
		p.prevEpochMaxB = p.curEpochMaxB
		p.curEpochMaxB = p.curBurst
		p.epochPkts = 0
	}
}

func (p *physicalLossTracker) rawLossRate() float64 {
	if p.outcomeCount == 0 {
		return 0
	}
	return float64(p.windowLost) / float64(p.outcomeCount)
}

func (p *physicalLossTracker) recentMaxBurst() int {
	m := p.curEpochMaxB
	if p.prevEpochMaxB > m {
		m = p.prevEpochMaxB
	}
	if p.curBurst > m {
		m = p.curBurst
	}
	return m
}

// DualLayerRCTL implements the dual-layer rate and FEC controller separating
// physical link metrics from clean logical stream metrics exposed to Apple RCTL.
// Physical outer sequence numbers are tracked independently per LegID (Video1,
// Video2, Audio) so independent sequence spaces never collide.
type DualLayerRCTL struct {
	mu  sync.Mutex
	cfg RCTLConfig

	physTrackers [numRelayLegs]physicalLossTracker
	cleanOWRD    owrdTracker
	physOWRD     owrdTracker

	// Direct telemetry overrides when acting as sender-side controller driven by receiver TelemetryReport.
	useRemoteMetrics bool
	remoteRawLoss    float64
	remoteUnrecLoss  float64
	remoteMaxBurst   int
	remoteBurstAvg   float64
	remoteCleanOWRD  time.Duration
	remotePhysOWRD   time.Duration

	// Recovery and logical stream counters.
	fecRecovered             uint64
	rtxRecovered             uint64
	rtxSent                  atomic.Uint64
	dataSent                 atomic.Uint64
	unrecovered              uint64
	logicalDelivered         uint64
	recoveredSamplesExcluded uint64

	rtt            time.Duration
	rttAtomic      atomic.Int64
	lastRTT        time.Duration
	lastRTTAtomic  atomic.Int64
	minRTT         time.Duration
	physOWRDAtomic atomic.Int64

	// Symmetric RTT/OWD route-step detection state (Wi-Fi <-> Tailscale/DERP roaming).
	routeStepSince  time.Time
	routeStepMinQ   time.Duration
	routeStepMinRTT time.Duration
	routeStepResets uint64

	// Congestion state machine.
	congState       CongestionState
	congStateAtomic atomic.Uint32
	elevatedSince   time.Time
	activeSince     time.Time
	clearSince      time.Time
	congestionEvts  uint64
	fecBackoffCount uint64

	// Dynamic FEC state.
	currentM       int
	currentMAtomic atomic.Int32
	hasPhysLoss    atomic.Bool
	peakM          int
	lastMChange    time.Time
	lowLossSince   time.Time
	action         string
}

// NewDualLayerRCTL creates a dual-layer RCTL controller with the given config.
func NewDualLayerRCTL(cfg RCTLConfig) *DualLayerRCTL {
	cfg = defaultRCTLConfig(cfg)
	initAction := "PASS_CLEAN_LAN"
	if cfg.DisableFEC {
		initAction = "PHASE1_RTX_ONLY"
	}
	return &DualLayerRCTL{
		cfg:    cfg,
		action: initAction,
	}
}

// OnDataSent tracks outgoing original data packets on the sender side.
func (c *DualLayerRCTL) OnDataSent() {
	c.dataSent.Add(1)
}

// OnRTXSent tracks outgoing RTX packets on the sender side.
func (c *DualLayerRCTL) OnRTXSent() {
	c.rtxSent.Add(1)
}

// OnOriginalPacket records a clean, non-recovered original TypeData packet arrival
// on the default video leg (LegVideo1).
func (c *DualLayerRCTL) OnOriginalPacket(seq uint32, now time.Time) {
	c.OnOriginalPacketForLeg(LegVideo1, seq, now)
}

// OnOriginalPacketForLeg records a clean, non-recovered original TypeData packet
// arrival on the specified leg, keeping per-leg outer sequence spaces isolated.
func (c *DualLayerRCTL) OnOriginalPacketForLeg(legID LegID, seq uint32, now time.Time) {
	idx := int(legID)
	if idx < 0 || idx >= numRelayLegs {
		idx = int(LegVideo1)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.physTrackers[idx].onOriginalSeq(seq)
	c.logicalDelivered++
	c.recomputeLocked(now)
}

// LegLossStats returns per-leg physical loss metrics for legID.
func (c *DualLayerRCTL) LegLossStats(legID LegID) (rawLoss float64, maxBurst int, expected, lost uint64) {
	idx := int(legID)
	if idx < 0 || idx >= numRelayLegs {
		return 0, 0, 0, 0
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	t := &c.physTrackers[idx]
	return t.rawLossRate(), t.recentMaxBurst(), t.totalExpected, t.totalLost
}

// OnPhysicalTimingProbe feeds a clean forward-path timing sample (ControlPing or
// clean unrecovered packet) into BOTH physical OWRD and Apple-facing CleanOWRD.
func (c *DualLayerRCTL) OnPhysicalTimingProbe(sendTimeNS, recvTimeNS int64, now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	_, physRawQ := c.physOWRD.observeWithRawQueue(sendTimeNS, recvTimeNS, now)
	cleanOWRD, _ := c.cleanOWRD.observeWithRawQueue(sendTimeNS, recvTimeNS, now)
	inStepCandidate, didReset := c.evaluateRouteStepLocked(physRawQ, now)
	if !inStepCandidate && !didReset {
		c.updateCongestionLocked(cleanOWRD, now)
	}
	c.recomputeLocked(now)
}

// OnRecoveredPacket records an FEC- or RTX-recovered packet.
// By design, this updates recovery telemetry ONLY and NEVER feeds the delayed
// recovery arrival into CleanOWRD so Apple RCTL OWRD is never poisoned.
func (c *DualLayerRCTL) OnRecoveredPacket(method DeliveryMethod, _ time.Duration, now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch method {
	case DeliveredFEC:
		c.fecRecovered++
	case DeliveredRTX:
		c.rtxRecovered++
	}
	c.logicalDelivered++
	c.recoveredSamplesExcluded++
	c.recomputeLocked(now)
}

// OnUnrecoveredLoss records packets that remained lost after both FEC and RTX.
func (c *DualLayerRCTL) OnUnrecoveredLoss(count int, now time.Time) {
	if count <= 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.unrecovered += uint64(count)
	c.recomputeLocked(now)
}

// OnRTT updates smoothed RTT using RFC 6298 alpha=1/8 EWMA and maintains
// the rolling baseline minRTT for symmetric route-step detection.
func (c *DualLayerRCTL) OnRTT(sample time.Duration) {
	if sample <= 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.lastRTT = sample
	c.lastRTTAtomic.Store(int64(sample))
	if c.minRTT == 0 || sample < c.minRTT {
		c.minRTT = sample
	}
	if c.rtt == 0 {
		c.rtt = sample
	} else {
		c.rtt = (c.rtt*7 + sample) / 8
	}
	c.rttAtomic.Store(int64(c.rtt))
}

// RTT returns the current smoothed round-trip time.
func (c *DualLayerRCTL) RTT() time.Duration {
	return time.Duration(c.rttAtomic.Load())
}

// LastRTT returns the latest raw round-trip time sample, falling back to
// smoothed RTT() when no raw sample has been recorded yet.
func (c *DualLayerRCTL) LastRTT() time.Duration {
	if v := c.lastRTTAtomic.Load(); v > 0 {
		return time.Duration(v)
	}
	return c.RTT()
}

// PhysicalOWRD returns the latest physical queuing delay lock-free.
func (c *DualLayerRCTL) PhysicalOWRD() time.Duration {
	return time.Duration(c.physOWRDAtomic.Load())
}

// HasPhysicalLoss reports whether raw physical loss >= 0.3% or any recent loss burst is active.
func (c *DualLayerRCTL) HasPhysicalLoss() bool {
	return c.hasPhysLoss.Load()
}

// ApplyRemoteTelemetry ingests a receiver TelemetryReport on the sender side and
// updates dynamic FEC m and congestion state accordingly.
func (c *DualLayerRCTL) ApplyRemoteTelemetry(rep TelemetryReport, now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()

	c.useRemoteMetrics = true
	c.remoteRawLoss = float64(rep.RawLossPermille) / 1000.0
	c.remoteUnrecLoss = float64(rep.UnrecoveredLossPermille) / 1000.0
	c.remoteMaxBurst = int(rep.MaxBurstLen)
	c.remoteBurstAvg = float64(rep.BurstAvgTenths) / 10.0
	c.remoteCleanOWRD = time.Duration(rep.CleanOWRDUS) * time.Microsecond
	c.remotePhysOWRD = time.Duration(rep.PhysicalOWRDUS) * time.Microsecond
	if rep.RTTUS > 0 {
		sample := time.Duration(rep.RTTUS) * time.Microsecond
		if c.rtt == 0 {
			c.rtt = sample
			c.rttAtomic.Store(int64(c.rtt))
		}
		if c.lastRTT == 0 {
			c.lastRTT = sample
			c.lastRTTAtomic.Store(int64(sample))
		}
		if c.minRTT == 0 || sample < c.minRTT {
			c.minRTT = sample
		}
	}
	c.fecRecovered = uint64(rep.FECRecovered)
	c.rtxRecovered = uint64(rep.RTXRecovered)

	// Adopt congestion state directly from receiver's sustained OWRD state machine
	// (or reinforce with local OWRD evaluation).
	prevState := c.congState
	remoteState := CongestionState(rep.CongestionState)
	if remoteState > CongestionActive {
		remoteState = CongestionActive
	}
	c.congState = remoteState
	if prevState != CongestionActive && c.congState == CongestionActive {
		c.congestionEvts++
	}
	c.recomputeLocked(now)
}

// BuildTelemetryReport builds a compact wire TelemetryReport from receiver state.
func (c *DualLayerRCTL) BuildTelemetryReport(now time.Time) TelemetryReport {
	c.mu.Lock()
	defer c.mu.Unlock()

	rawLoss := c.currentRawLossLocked()
	unrecLoss := c.currentUnrecLossLocked()
	cleanOWRD := c.currentCleanOWRDLocked()
	physOWRD := c.currentPhysOWRDLocked()

	clampPermille := func(r float64) uint16 {
		v := int(math.Round(r * 1000.0))
		if v < 0 {
			return 0
		}
		if v > 1000 {
			return 1000
		}
		return uint16(v)
	}
	burst := c.currentMaxBurstLocked()
	if burst > 255 {
		burst = 255
	}
	burstAvgTenths := int(math.Round(c.currentBurstAvgLocked() * 10.0))
	if burstAvgTenths < 0 {
		burstAvgTenths = 0
	}
	if burstAvgTenths > 255 {
		burstAvgTenths = 255
	}

	return TelemetryReport{
		TimestampNS:             now.UnixNano(),
		RawLossPermille:         clampPermille(rawLoss),
		UnrecoveredLossPermille: clampPermille(unrecLoss),
		MaxBurstLen:             uint8(burst),
		CongestionState:         uint8(c.congState),
		CleanOWRDUS:             uint32(max(int64(0), cleanOWRD.Microseconds())),
		PhysicalOWRDUS:          uint32(max(int64(0), physOWRD.Microseconds())),
		RTTUS:                   uint32(max(int64(0), c.rtt.Microseconds())),
		FECRecovered:            uint32(c.fecRecovered),
		RTXRecovered:            uint32(c.rtxRecovered),
		RecommendedM:            uint8(c.currentM),
		BurstAvgTenths:          uint8(burstAvgTenths),
	}
}

// CurrentM returns the currently selected dynamic RS-FEC parity shard count (0..MaxM).
func (c *DualLayerRCTL) CurrentM() int {
	return int(c.currentMAtomic.Load())
}

// CongestionSignal returns the current congestion state exposed to Apple RCTL.
func (c *DualLayerRCTL) CongestionSignal() CongestionState {
	return CongestionState(c.congStateAtomic.Load())
}

// Snapshot returns a consistent point-in-time snapshot of both layers.
func (c *DualLayerRCTL) Snapshot() RCTLSnapshot {
	c.mu.Lock()
	defer c.mu.Unlock()

	rawLoss := c.currentRawLossLocked()
	unrecLoss := c.currentUnrecLossLocked()
	cleanOWRD := c.currentCleanOWRDLocked()
	physOWRD := c.currentPhysOWRDLocked()
	burstMax := c.currentMaxBurstLocked()

	var totalExpected, totalLost uint64
	for i := 0; i < numRelayLegs; i++ {
		totalExpected += c.physTrackers[i].totalExpected
		totalLost += c.physTrackers[i].totalLost
	}

	var fecRate float64
	if totalLost > 0 {
		fecRate = float64(c.fecRecovered) / float64(totalLost)
		if fecRate > 1 {
			fecRate = 1
		}
	}
	var rtxRate float64
	if dataSent := c.dataSent.Load(); dataSent > 0 {
		rtxRate = float64(c.rtxSent.Load()) / float64(dataSent)
	}

	bitrateScale := 1.0
	switch c.congState {
	case CongestionElevated:
		bitrateScale = 0.85
	case CongestionActive:
		bitrateScale = 0.65
	}

	return RCTLSnapshot{
		Physical: PhysicalMetrics{
			RawLossRate:     rawLoss,
			BurstLengthMax:  burstMax,
			BurstLengthAvg:  c.currentBurstAvgLocked(),
			FECRecoveryRate: fecRate,
			RTXRate:         rtxRate,
			PhysicalOWRD:    physOWRD,
			RTT:             c.rtt,
			RawExpected:     totalExpected,
			RawLost:         totalLost,
		},
		Logical: LogicalMetrics{
			UnrecoveredLossRate:      unrecLoss,
			CleanOWRD:                cleanOWRD,
			CongestionSignal:         c.congState,
			RecommendedBitrateScale:  bitrateScale,
			RecoveredSamplesExcluded: c.recoveredSamplesExcluded,
		},
		NominalK:         c.cfg.NominalK,
		CurrentM:         c.currentM,
		PeakM:            c.peakM,
		CongestionEvents: c.congestionEvts,
		FECBackoffCount:  c.fecBackoffCount,
		RouteStepResets:  c.routeStepResets,
		Action:           c.action,
	}
}

func (c *DualLayerRCTL) currentRawLossLocked() float64 {
	if c.useRemoteMetrics {
		return c.remoteRawLoss
	}
	var totalOutcomes, totalLost int
	for i := 0; i < numRelayLegs; i++ {
		totalOutcomes += c.physTrackers[i].outcomeCount
		totalLost += c.physTrackers[i].windowLost
	}
	if totalOutcomes == 0 {
		return 0
	}
	return float64(totalLost) / float64(totalOutcomes)
}

func (c *DualLayerRCTL) currentUnrecLossLocked() float64 {
	if c.useRemoteMetrics {
		return c.remoteUnrecLoss
	}
	denom := c.logicalDelivered + c.unrecovered
	if denom == 0 {
		return 0
	}
	return float64(c.unrecovered) / float64(denom)
}

func (c *DualLayerRCTL) currentMaxBurstLocked() int {
	if c.useRemoteMetrics {
		return c.remoteMaxBurst
	}
	maxB := 0
	for i := 0; i < numRelayLegs; i++ {
		if b := c.physTrackers[i].recentMaxBurst(); b > maxB {
			maxB = b
		}
	}
	return maxB
}

func (c *DualLayerRCTL) currentBurstAvgLocked() float64 {
	if c.useRemoteMetrics {
		return c.remoteBurstAvg
	}
	var weightedSum float64
	var totalEvents uint64
	for i := 0; i < numRelayLegs; i++ {
		cnt := c.physTrackers[i].burstEventCnt
		if cnt > 0 {
			weightedSum += c.physTrackers[i].burstAvg * float64(cnt)
			totalEvents += cnt
		}
	}
	if totalEvents == 0 {
		return 0
	}
	return weightedSum / float64(totalEvents)
}

func (c *DualLayerRCTL) currentCleanOWRDLocked() time.Duration {
	if c.useRemoteMetrics {
		return c.remoteCleanOWRD
	}
	return c.cleanOWRD.value()
}

func (c *DualLayerRCTL) currentPhysOWRDLocked() time.Duration {
	if c.useRemoteMetrics {
		return c.remotePhysOWRD
	}
	return c.physOWRD.value()
}

// evaluateRouteStepLocked detects a symmetric path/route latency step (such as
// roaming between Wi-Fi and a Tailscale/DERP hop) where both forward OWD and
// round-trip RTT jump cleanly together under low packet loss.
//
// While a symmetric plateau is accumulating toward RouteStepSustain (350ms),
// congestion escalation is held off; once sustained, both OWD and minRTT
// baselines reset cleanly without triggering congestion backoff or FEC shedding.
func (c *DualLayerRCTL) evaluateRouteStepLocked(rawQueue time.Duration, now time.Time) (inCandidate bool, didReset bool) {
	curRTT := c.lastRTT
	if curRTT == 0 {
		curRTT = c.rtt
	}
	if c.minRTT <= 0 || curRTT <= c.minRTT || rawQueue < routeStepMinOWD || c.currentRawLossLocked() >= routeStepMaxLoss {
		c.routeStepSince = time.Time{}
		c.routeStepMinQ = 0
		c.routeStepMinRTT = 0
		return false, false
	}

	candMinQ := rawQueue
	candMinRTT := curRTT
	if !c.routeStepSince.IsZero() {
		if c.routeStepMinQ < candMinQ {
			candMinQ = c.routeStepMinQ
		}
		if c.routeStepMinRTT < candMinRTT {
			candMinRTT = c.routeStepMinRTT
		}
	}

	rttDelta := candMinRTT - c.minRTT
	// Trigger on either large one-way step (minQ > 42ms) or symmetric RTT step
	// (> 42ms with minQ >= 20ms, e.g. +50ms RTT / +25ms OWD), requiring RTT delta
	// to scale symmetrically with minQ in [1.4, 2.55].
	largeEnough := candMinQ > routeStepMinDelta || (candMinQ >= routeStepMinOWD && rttDelta > routeStepMinDelta)
	minQF := float64(candMinQ)
	rttDeltaF := float64(rttDelta)
	symmetric := rttDelta > 0 && rttDeltaF >= routeStepMinRatio*minQF && rttDeltaF <= routeStepMaxRatio*minQF

	if !largeEnough || !symmetric {
		c.routeStepSince = time.Time{}
		c.routeStepMinQ = 0
		c.routeStepMinRTT = 0
		return false, false
	}

	if c.routeStepSince.IsZero() {
		c.routeStepSince = now
		c.routeStepMinQ = candMinQ
		c.routeStepMinRTT = candMinRTT
		return true, false
	}

	c.routeStepMinQ = candMinQ
	c.routeStepMinRTT = candMinRTT

	if now.Sub(c.routeStepSince) >= c.cfg.RouteStepSustain {
		c.physOWRD.shiftBaseline(c.routeStepMinQ, now)
		c.cleanOWRD.shiftBaseline(c.routeStepMinQ, now)
		c.minRTT = c.routeStepMinRTT
		c.rtt = c.routeStepMinRTT
		c.rttAtomic.Store(int64(c.rtt))
		c.routeStepSince = time.Time{}
		c.routeStepMinQ = 0
		c.routeStepMinRTT = 0
		c.congState = CongestionNone
		c.elevatedSince = time.Time{}
		c.activeSince = time.Time{}
		c.clearSince = time.Time{}
		c.routeStepResets++
		c.syncAtomicsLocked()
		return false, true
	}
	return true, false
}

func (c *DualLayerRCTL) updateCongestionLocked(owrd time.Duration, now time.Time) {
	rawLoss := c.currentRawLossLocked()

	// Empty-queue wireless random loss discrimination:
	// When physical queuing delay is low (<= ClearQueueThreshold, default 10ms),
	// loss is random wireless corruption rather than bottleneck bufferbloat.
	// Keep CongestionState = None (or clear once sustained) so FEC protects the
	// stream without signaling Apple RCTL to slash encoder bitrate.
	if owrd <= c.cfg.ClearQueueThreshold {
		c.activeSince = time.Time{}
		c.elevatedSince = time.Time{}
		if c.clearSince.IsZero() {
			c.clearSince = now
		}
		if now.Sub(c.clearSince) >= c.cfg.ClearSustain && c.congState != CongestionNone {
			c.congState = CongestionNone
		}
		return
	}

	// Active congestion requires BOTH elevated queuing delay (>= 30ms) AND
	// elevated loss (> 6%), OR severe sustained queuing delay (>= 50ms).
	activeCondition := owrd >= c.cfg.SevereQueueThreshold ||
		(owrd >= c.cfg.ActiveQueueThreshold && rawLoss > c.cfg.ActiveLossThreshold)

	if activeCondition {
		c.clearSince = time.Time{}
		if c.elevatedSince.IsZero() {
			c.elevatedSince = now
		}
		if c.activeSince.IsZero() {
			c.activeSince = now
		}
		if now.Sub(c.activeSince) >= c.cfg.ActiveSustain {
			if c.congState != CongestionActive {
				c.congState = CongestionActive
				c.congestionEvts++
			}
			return
		}
		if now.Sub(c.elevatedSince) >= c.cfg.ElevatedSustain && c.congState < CongestionElevated {
			c.congState = CongestionElevated
		}
		return
	}

	if owrd >= c.cfg.ElevatedQueueThreshold {
		c.activeSince = time.Time{}
		c.clearSince = time.Time{}
		if c.elevatedSince.IsZero() {
			c.elevatedSince = now
		}
		if now.Sub(c.elevatedSince) >= c.cfg.ElevatedSustain && c.congState < CongestionElevated {
			c.congState = CongestionElevated
		}
		return
	}

	// Hysteresis band between ClearQueueThreshold (10ms) and ElevatedQueueThreshold (16ms).
	c.activeSince = time.Time{}
	c.elevatedSince = time.Time{}
	if c.congState != CongestionNone && rawLoss == 0 {
		if c.clearSince.IsZero() {
			c.clearSince = now
		}
		if now.Sub(c.clearSince) >= 1500*time.Millisecond {
			c.congState = CongestionNone
			c.clearSince = time.Time{}
		}
		return
	}
	c.clearSince = time.Time{}
}

func (c *DualLayerRCTL) syncAtomicsLocked() {
	c.currentMAtomic.Store(int32(c.currentM))
	c.congStateAtomic.Store(uint32(c.congState))
	c.physOWRDAtomic.Store(int64(c.currentPhysOWRDLocked()))
	rawLoss := c.currentRawLossLocked()
	burstMax := c.currentMaxBurstLocked()
	c.hasPhysLoss.Store(rawLoss >= 0.003 || burstMax > 0)
}

func (c *DualLayerRCTL) recomputeLocked(now time.Time) {
	defer c.syncAtomicsLocked()
	if c.cfg.DisableFEC {
		c.currentM = 0
		if c.congState == CongestionActive {
			c.action = "CONGESTION_SIGNAL_RCTL"
		} else {
			c.action = "PHASE1_RTX_ONLY"
		}
		return
	}

	// Rule 1 (Congestion safety first): Sustained queuing delay overrides loss-driven FEC.
	// Reduce/disable FEC first and signal Apple RCTL to reduce encoder bitrate instead of
	// pouring extra parity packets onto a congested bottleneck queue.
	if c.congState == CongestionActive {
		if c.currentM > 0 {
			c.fecBackoffCount++
		}
		c.currentM = 0
		c.lastMChange = now
		c.action = "FEC_BACKOFF_SIGNAL_RCTL"
		return
	}

	if c.congState == CongestionElevated {
		if c.currentM > 1 {
			c.currentM = 1
			c.fecBackoffCount++
			c.lastMChange = now
		}
		c.action = "FEC_SHED_ELEVATED_QUEUE"
		return
	}

	// Rule 2 (Stable queuing delay): Adapt FEC parity dynamically to raw physical loss & bursts.
	// Distinguish true bursty loss (mean burst length >= 1.8) from i.i.d. random loss (~1.05-1.15).
	rawLoss := c.currentRawLossLocked()
	burstMax := c.currentMaxBurstLocked()
	burstAvg := c.currentBurstAvgLocked()
	isBursty := burstAvg >= 1.8 && burstMax >= 3

	desiredM := 0
	reason := "PASS_CLEAN_LAN"

	switch {
	case rawLoss < 0.003 && burstMax == 0:
		desiredM = 0
		reason = "PASS_CLEAN_LAN"
	case isBursty && burstMax >= 4:
		desiredM = 4
		reason = "FEC_RAMP_BURST_LOSS"
	case isBursty:
		desiredM = 3
		reason = "FEC_RAMP_BURST_LOSS"
	case rawLoss >= 0.14:
		desiredM = 4
		reason = "FEC_RAMP_RANDOM_LOSS"
	case rawLoss >= 0.075:
		desiredM = 3
		reason = "FEC_RAMP_RANDOM_LOSS"
	case rawLoss >= 0.025:
		desiredM = 2
		reason = "FEC_RAMP_RANDOM_LOSS"
	default:
		desiredM = 1
		reason = "FEC_RAMP_RANDOM_LOSS"
	}

	if desiredM > c.cfg.MaxM {
		desiredM = c.cfg.MaxM
	}

	// RTT-aware LAN bandwidth preservation: on low-RTT paths (< 12ms) where fast
	// RTX handles isolated single-packet losses cleanly, cap FEC parity at m <= 1
	// when raw loss < 2.5% and maxBurst <= 1 to preserve LAN bandwidth for video.
	lowRTTLightLoss := c.rtt > 0 && c.rtt < 12*time.Millisecond && rawLoss < 0.025 && burstMax <= 1
	if lowRTTLightLoss {
		if desiredM > 1 {
			desiredM = 1
		}
		if c.currentM > 1 {
			c.currentM = 1
			c.lastMChange = now
		}
	}

	// Fast ramp-up, damped ramp-down to avoid oscillation.
	if desiredM > c.currentM {
		c.currentM = desiredM
		if c.currentM > c.peakM {
			c.peakM = c.currentM
		}
		c.lastMChange = now
		c.lowLossSince = time.Time{}
		c.action = reason
	} else if desiredM < c.currentM {
		if c.lowLossSince.IsZero() {
			c.lowLossSince = now
		}
		if now.Sub(c.lowLossSince) >= c.cfg.RampDownHold {
			c.currentM--
			c.lastMChange = now
			c.lowLossSince = now
			if c.currentM == 0 {
				c.action = "PASS_CLEAN_LAN"
			} else {
				c.action = reason
			}
		}
	} else {
		c.lowLossSince = time.Time{}
		if c.congestionEvts == 0 || c.action == "PASS_CLEAN_LAN" {
			c.action = reason
		}
	}
}
