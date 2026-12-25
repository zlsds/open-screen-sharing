package media

import (
	"math"
	"time"
)

// AVConference VCRateControlOWRDEstimator uses short-average weights 0.9/0.1
// and long-average weights 0.9999/0.0001 (AVConference 2235.63.5.2,
// macOS 27.0.1 26A434, UUID 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
// -[VCRateControlOWRDEstimator calculateOWRDWithSendTime:receiveTime:roundTripTime:] 0x1c0f14340..0x1c0f1436c;
// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
// -[VCRateControlOWRDEstimator calculateOWRDWithSendTime:receiveTime:roundTripTime:] 0x1c058efd8..0x1c058f004).
type owrdEstimator struct {
	send         owrdClock
	receive      owrdReceiveClock
	firstSend    float64
	firstReceive float64
	short        float64
	long         float64
	hasLag       bool
	value        float64
	spurious     int
}

type owrdClock struct {
	started    bool
	base       uint32
	last       uint32
	wraps      uint64
	hasSeen    bool
	seen       uint32
	step       float64
	spike      bool
	disorder   int
	disorderAt uint32
}

type owrdReceiveClock struct {
	started    bool
	base       float64
	last       float64
	hasSeen    bool
	seen       float64
	step       float64
	spike      bool
	disorder   int
	disorderAt float64
}

const (
	owrdSpuriousLag    = 30
	owrdResetAfter     = 30
	owrdSpikeFactor    = 10
	owrdSettledFactor  = 1.2
	owrdReceiveMinStep = 5.0
)

func (e *owrdEstimator) sample(timestamp uint32, clockRate float64, arrivalMilliseconds float64) {
	if math.IsNaN(arrivalMilliseconds) || math.IsInf(arrivalMilliseconds, 0) {
		return
	}
	if e.receive.started && arrivalMilliseconds-e.receive.base <= e.receive.last {
		return
	}
	send := e.send.relative(e, timestamp, clockRate)
	if send < 0 {
		if !e.receive.started && e.send.started {
			e.receive.relative(e, arrivalMilliseconds)
		}
		return
	}
	receive := e.receive.relative(e, arrivalMilliseconds)
	if receive < 0 {
		return
	}
	if !e.hasLag {
		e.firstSend = send
		e.firstReceive = receive
	}
	lag := (receive - e.firstReceive) - (send - e.firstSend)
	if !e.hasLag {
		e.short, e.long = lag, lag
		e.hasLag = true
	}
	if lag-e.short > owrdSpuriousLag || e.long-lag > owrdSpuriousLag {
		if e.send.spike || e.receive.spike {
			e.spurious = 0
			return
		}
		e.spurious++
		if e.spurious > owrdResetAfter {
			e.reset()
		}
		return
	}
	e.spurious = 0
	e.long = 0.9999*e.long + 0.0001*lag
	e.short = 0.9*e.short + 0.1*lag
	e.value = e.short - e.long
	if e.value < 0 {
		e.long = e.short
		e.value = 0
	}
}

// AVConference resetOWRDEstimation preserves the OWRD result and both
// timestamp wrap counters (AVConference 2235.63.5.2, macOS 27.0.1 26A434,
// UUID 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
// -[VCRateControlOWRDEstimator resetOWRDEstimation] 0x1c0f158c4..0x1c0f158dc;
// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
// -[VCRateControlOWRDEstimator resetOWRDEstimation] 0x1c059055c..0x1c0590574).
func (e *owrdEstimator) reset() {
	wraps := e.send.wraps
	e.send = owrdClock{wraps: wraps}
	e.receive = owrdReceiveClock{}
	e.firstSend, e.firstReceive, e.short, e.long = 0, 0, 0, 0
	e.hasLag = false
	e.spurious = 0
}

func (c *owrdReceiveClock) relative(e *owrdEstimator, arrivalMilliseconds float64) float64 {
	if !c.started {
		*c = owrdReceiveClock{
			started: true,
			base:    arrivalMilliseconds,
		}
		return -1
	}
	relative := arrivalMilliseconds - c.base
	if relative <= c.last {
		return -1
	}
	if c.dropped(e, arrivalMilliseconds) || !c.started {
		return -2
	}
	c.last = relative
	return relative / 1000.0
}

func (c *owrdReceiveClock) dropped(e *owrdEstimator, arrivalMilliseconds float64) bool {
	if !c.hasSeen {
		c.hasSeen = true
		c.seen = arrivalMilliseconds
		return false
	}
	step := arrivalMilliseconds - c.seen
	dropped := false
	switch {
	case c.step <= 0:
	case step < 0:
		dropped = true
		c.outOfOrder(e, arrivalMilliseconds)
	case step > max(c.step, owrdReceiveMinStep)*owrdSpikeFactor:
		c.spike = true
		c.disorder = 0
		dropped = true
		c.outOfOrder(e, arrivalMilliseconds)
	default:
		if c.spike && step < c.step*owrdSettledFactor {
			e.reset()
			return true
		}
		c.disorder = 0
		c.seen = arrivalMilliseconds
		c.spike = false
	}
	if !c.started {
		return true
	}
	if c.step == 0 {
		c.step = step
	} else {
		c.step = 0.9*c.step + 0.1*step
	}
	return dropped
}

func (c *owrdReceiveClock) outOfOrder(e *owrdEstimator, arrivalMilliseconds float64) {
	if arrivalMilliseconds >= c.disorderAt {
		c.disorder++
	} else {
		c.disorder = 0
	}
	c.disorderAt = arrivalMilliseconds
	if c.disorder > owrdResetAfter {
		e.reset()
	}
}

func (c *owrdClock) relative(e *owrdEstimator, timestamp uint32, rate float64) float64 {
	if !c.started {
		c.started = true
		c.base = timestamp
	}
	relative := timestamp - c.base
	if relative == c.last {
		return -1
	}
	if c.dropped(e, timestamp) || !c.started {
		return -2
	}
	if relative-c.last <= 0x7ffffffe {
		if relative < c.last {
			c.wraps++
		}
		c.last = relative
	}
	// AVConference counts each 32-bit timestamp wrap as 2^32-1
	// (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID
	// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// -[VCRateControlOWRDEstimator relativeSendTimeWithTimestamp:timestampRate:] 0x1c0f13af8..0x1c0f13b20,
	// -[VCRateControlOWRDEstimator relativeReceiveTimeWithTimestamp:timestampRate:] 0x1c0f13dc0..0x1c0f13de8;
	// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
	// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// -[VCRateControlOWRDEstimator relativeSendTimeWithTimestamp:timestampRate:] 0x1c058e790..0x1c058e7b8,
	// -[VCRateControlOWRDEstimator relativeReceiveTimeWithTimestamp:timestampRate:] 0x1c058ea58..0x1c058ea80).
	return float64(c.wraps*math.MaxUint32+uint64(relative)) / rate
}

func (c *owrdClock) dropped(e *owrdEstimator, timestamp uint32) bool {
	if !c.hasSeen {
		c.hasSeen = true
		c.seen = timestamp
		return false
	}
	step := timestamp - c.seen
	dropped := false
	switch {
	case c.step <= 0:
	case step >= 0x7fffffff:
		dropped = true
		c.outOfOrder(e, timestamp)
	case step > saturatingUint32(c.step*owrdSpikeFactor):
		c.spike = true
		c.disorder = 0
		dropped = true
		c.outOfOrder(e, timestamp)
	default:
		if c.spike && step < saturatingUint32(c.step*owrdSettledFactor) {
			e.reset()
			return true
		}
		c.disorder = 0
		c.seen = timestamp
		c.spike = false
	}
	if !c.started {
		return true
	}
	if c.step == 0 {
		c.step = float64(step)
	} else {
		c.step = 0.9*c.step + 0.1*float64(step)
	}
	return dropped
}

func (c *owrdClock) outOfOrder(e *owrdEstimator, timestamp uint32) {
	if timestamp-c.disorderAt <= 0x7ffffffe {
		c.disorder++
	} else {
		c.disorder = 0
	}
	c.disorderAt = timestamp
	if c.disorder > owrdResetAfter {
		e.reset()
	}
}

func saturatingUint32(value float64) uint32 {
	switch {
	case !(value > 0):
		return 0
	case value >= math.MaxUint32:
		return math.MaxUint32
	default:
		return uint32(value)
	}
}

const (
	defaultMinBitrateKbps  = float64(minimumVideoBitrate) / 1000.0
	defaultMaxBitrateKbps  = float64(maximumVideoBitrate) / 1000.0
	absoluteMinBitrateKbps = 250.0
	absoluteMaxBitrateKbps = float64(math.MaxUint16)

	bwDecreaseCooldown     = 250 * time.Millisecond
	bwPostCongestionHold   = 300 * time.Millisecond
	bwRateWindowMin        = 100 * time.Millisecond
	bwMaxTickInterval      = 500 * time.Millisecond
	bwMildLossThreshold    = 0.02
	bwModerateLossThresh   = 0.08
	bwSevereLossThresh     = 0.15
	bwOWRDHoldThreshold    = 0.015
	bwOWRDRisingThreshold  = 0.025
	bwOWRDRisingDelta      = 0.004
	bwOWRDHighThreshold    = 0.060
	bwOWRDSevereThreshold  = 0.120

	baseReceiveQueueTargetMs = 20
	maxReceiveQueueTargetMs  = 150
)

// bandwidthEstimator is a zero-allocation, monotonic-clock receiver capacity
// estimator (AIMD driven by burst/interval loss and OWRD growth) strictly
// bounded within negotiated [minKbps, maxKbps].
type bandwidthEstimator struct {
	minKbps          float64
	maxKbps          float64
	estimateKbps     float64
	recvRateKbps     float64
	hasRecvRate      bool
	ewmaLoss         float64
	prevOWRD         float64
	hasPrevOWRD      bool
	hasUpdate        bool
	lastUpdate       time.Duration
	lastDecrease     time.Duration
	hasDecrease      bool
	windowStart      time.Duration
	hasWindowStart   bool
	windowBytes      uint64
	intervalReceived uint32
	cleanDuration    time.Duration
}

func newBandwidthEstimator(minBps, maxBps int64) bandwidthEstimator {
	var e bandwidthEstimator
	e.configure(minBps, maxBps)
	return e
}

func initialBitrateKbps(minKbps, maxKbps float64) float64 {
	return minKbps + (maxKbps-minKbps)*0.35
}

func clampBitrateKbps(kbps, minKbps, maxKbps float64) float64 {
	if math.IsNaN(kbps) || math.IsInf(kbps, 0) {
		return minKbps
	}
	return min(max(kbps, minKbps), maxKbps)
}

func (e *bandwidthEstimator) ensureInitialized() {
	if e.minKbps > 0 && e.maxKbps >= e.minKbps && e.estimateKbps > 0 {
		return
	}
	e.configureKbps(defaultMinBitrateKbps, defaultMaxBitrateKbps)
}

func (e *bandwidthEstimator) configure(minBps, maxBps int64) {
	minKbps := defaultMinBitrateKbps
	if minBps > 0 {
		minKbps = float64(minBps) / 1000.0
	}
	maxKbps := defaultMaxBitrateKbps
	if maxBps > 0 {
		maxKbps = float64(maxBps) / 1000.0
	}
	e.configureKbps(minKbps, maxKbps)
}

func (e *bandwidthEstimator) configureKbps(minKbps, maxKbps float64) {
	minKbps = clampBitrateKbps(minKbps, absoluteMinBitrateKbps, absoluteMaxBitrateKbps)
	maxKbps = clampBitrateKbps(maxKbps, minKbps, absoluteMaxBitrateKbps)
	e.minKbps = minKbps
	e.maxKbps = maxKbps
	if e.estimateKbps <= 0 {
		e.estimateKbps = initialBitrateKbps(minKbps, maxKbps)
	} else {
		e.estimateKbps = clampBitrateKbps(e.estimateKbps, minKbps, maxKbps)
	}
}

func (e *bandwidthEstimator) observePacket(bytes int, elapsed time.Duration) {
	e.ensureInitialized()
	if !e.hasWindowStart {
		e.windowStart = elapsed
		e.hasWindowStart = true
	}
	if bytes > 0 {
		e.windowBytes += uint64(bytes)
	}
	e.intervalReceived++
}

func (e *bandwidthEstimator) onStale() {
	e.hasUpdate = false
	e.hasWindowStart = false
	e.windowBytes = 0
	e.intervalReceived = 0
	e.hasPrevOWRD = false
	e.prevOWRD = 0
	e.ewmaLoss *= 0.5
}

func (e *bandwidthEstimator) estimateUint16() uint16 {
	e.ensureInitialized()
	clamped := clampBitrateKbps(e.estimateKbps, e.minKbps, e.maxKbps)
	rounded := math.Round(clamped)
	if rounded >= absoluteMaxBitrateKbps {
		return math.MaxUint16
	}
	if rounded <= 0 {
		return 0
	}
	return uint16(rounded)
}

func (e *bandwidthEstimator) update(elapsed time.Duration, burstLoss uint32, lostPackets uint32, owrdSec float64) uint16 {
	e.ensureInitialized()
	if math.IsNaN(owrdSec) || math.IsInf(owrdSec, 0) || owrdSec < 0 {
		owrdSec = 0
	}

	if e.hasWindowStart {
		if winDur := elapsed - e.windowStart; winDur >= bwRateWindowMin {
			if e.windowBytes > 0 && winDur <= bwMaxTickInterval*2 {
				instKbps := float64(e.windowBytes*8) / winDur.Seconds() / 1000.0
				if !e.hasRecvRate {
					e.recvRateKbps = instKbps
					e.hasRecvRate = true
				} else {
					e.recvRateKbps = 0.75*e.recvRateKbps + 0.25*instKbps
				}
			}
			e.windowStart = elapsed
			e.windowBytes = 0
		}
	}

	received := e.intervalReceived
	e.intervalReceived = 0
	lossRate := 0.0
	if lostPackets > 0 {
		if total := uint64(received) + uint64(lostPackets); total > 0 {
			lossRate = float64(lostPackets) / float64(total)
		}
	}
	if lostPackets > 0 {
		if lossRate > e.ewmaLoss {
			e.ewmaLoss = 0.60*e.ewmaLoss + 0.40*lossRate
		} else {
			e.ewmaLoss = 0.85*e.ewmaLoss + 0.15*lossRate
		}
	} else {
		e.ewmaLoss *= 0.80
		if e.ewmaLoss < 1e-4 {
			e.ewmaLoss = 0
		}
	}

	if !e.hasUpdate {
		e.hasUpdate = true
		e.lastUpdate = elapsed
		e.prevOWRD = owrdSec
		e.hasPrevOWRD = true
		return e.estimateUint16()
	}

	dt := elapsed - e.lastUpdate
	if dt <= 0 {
		return e.estimateUint16()
	}
	e.lastUpdate = elapsed
	if dt > bwMaxTickInterval {
		dt = bwMaxTickInterval
	}

	owrdDelta := 0.0
	if e.hasPrevOWRD {
		owrdDelta = owrdSec - e.prevOWRD
	}
	e.prevOWRD = 0.5*e.prevOWRD + 0.5*owrdSec
	e.hasPrevOWRD = true

	lossFactor := 1.0
	lossHold := false
	if lostPackets > 0 || burstLoss > 0 {
		effLoss := max(lossRate, e.ewmaLoss)
		switch {
		case effLoss >= bwSevereLossThresh || burstLoss >= 4:
			lossFactor = 0.80
		case effLoss >= bwModerateLossThresh || burstLoss >= 2:
			lossFactor = 0.88
		case effLoss >= bwMildLossThreshold:
			lossFactor = 0.94
		default:
			lossHold = true
		}
	} else if e.ewmaLoss >= bwMildLossThreshold {
		lossHold = true
	}

	owrdFactor := 1.0
	owrdHold := false
	switch {
	case owrdSec >= bwOWRDSevereThreshold:
		owrdFactor = 0.82
	case owrdSec >= bwOWRDHighThreshold:
		owrdFactor = 0.88
	case owrdSec >= bwOWRDRisingThreshold && owrdDelta >= bwOWRDRisingDelta:
		owrdFactor = 0.92
	case owrdSec >= bwOWRDHoldThreshold:
		owrdHold = true
	}

	factor := min(lossFactor, owrdFactor)
	switch {
	case factor < 1.0:
		e.cleanDuration = 0
		if !e.hasDecrease || elapsed-e.lastDecrease >= bwDecreaseCooldown {
			e.estimateKbps = max(e.minKbps, e.estimateKbps*factor)
			e.lastDecrease = elapsed
			e.hasDecrease = true
		}
	case lossHold || owrdHold:
		e.cleanDuration = 0
	default:
		if e.hasDecrease && elapsed-e.lastDecrease < bwPostCongestionHold {
			break
		}
		e.cleanDuration += dt
		span := e.maxKbps - e.minKbps
		incPerSec := max(250.0, 0.08*span)
		if e.hasDecrease && e.cleanDuration < time.Second {
			incPerSec *= 0.5
		}
		if e.hasRecvRate && e.cleanDuration >= 500*time.Millisecond && e.recvRateKbps > e.estimateKbps {
			target := min(e.recvRateKbps*1.10, e.maxKbps)
			fastInc := max(incPerSec, 0.15*span)
			e.estimateKbps = min(target, e.estimateKbps+fastInc*dt.Seconds())
		} else {
			e.estimateKbps = min(e.maxKbps, e.estimateKbps+incPerSec*dt.Seconds())
		}
	}

	e.estimateKbps = clampBitrateKbps(e.estimateKbps, e.minKbps, e.maxKbps)
	return e.estimateUint16()
}

func receiveQueueTarget(owrdSec float64, burstLoss uint32) uint8 {
	target := float64(baseReceiveQueueTargetMs)
	if !math.IsNaN(owrdSec) && !math.IsInf(owrdSec, 0) && owrdSec > 0 {
		target += owrdSec * 1000.0
	}
	if burstLoss > 0 {
		target += min(float64(burstLoss)*10.0, 40.0)
	}
	if target < baseReceiveQueueTargetMs {
		target = baseReceiveQueueTargetMs
	} else if target > maxReceiveQueueTargetMs {
		target = maxReceiveQueueTargetMs
	}
	return uint8(math.Round(target))
}
