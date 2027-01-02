package media

import (
	"encoding/binary"
	"math"
	"slices"
	"time"
)

const (
	rtcpFullIntraRequest    = 192
	rtcpSenderReport        = 200
	rtcpReceiverReport      = 201
	rtcpApplication         = 204
	maxReportBlocks         = 8
	senderClockWindow       = 30 * time.Second
	maxRateLossGaps         = 64
	maxRateLossExtraGaps    = 512
	rateLossReorderGrace    = 35 * time.Millisecond
	maxRateLossReorderGrace = 95 * time.Millisecond
	rateFeedbackStaleWindow = 250 * time.Millisecond
	// Severe first-interval bursts report immediately up to 8 packets; sustained
	// loss (lossStreak >= 2) remains uncapped up to the 15-packet wire limit.
	singleIntervalBurstLossCap = 8
)

type receptionStats struct {
	started          bool
	epoch            time.Time
	baseSequence     uint32
	highestSequence  uint32
	received         uint32
	expectedPrior    uint32
	receivedPrior    uint32
	jitter           float64
	lastTransit      float64
	hasTransit       bool
	lastSenderReport uint32
	senderReportAt   time.Time
	lastPacketAt     time.Time
}

func (r *receptionStats) record(sequence uint16, timestamp uint32, clockRate float64, arrival time.Time) uint32 {
	return r.recordWithRecovery(sequence, timestamp, clockRate, arrival, false)
}

func (r *receptionStats) recordWithRecovery(sequence uint16, timestamp uint32, clockRate float64, arrival time.Time, recovered bool) uint32 {
	r.lastPacketAt = arrival
	if !r.started {
		r.started = true
		r.epoch = arrival
		r.baseSequence = uint32(sequence)
		r.highestSequence = uint32(sequence)
		r.received = 1
		if !recovered {
			r.lastTransit = -float64(timestamp)
			r.hasTransit = true
		}
		return 1
	}
	previousHighest := r.highestSequence
	cycles := r.highestSequence &^ 0xffff
	highest := uint16(r.highestSequence)
	if sequenceNewer(sequence, highest) {
		if sequence < highest {
			cycles += 1 << 16
		}
		r.highestSequence = cycles | uint32(sequence)
	}
	r.received++
	if !recovered {
		transit := arrival.Sub(r.epoch).Seconds()*clockRate - float64(timestamp)
		if r.hasTransit {
			difference := math.Abs(transit - r.lastTransit)
			if difference < clockRate*10 {
				r.jitter += (difference - r.jitter) / 16
			}
		}
		r.lastTransit = transit
		r.hasTransit = true
	}
	return r.highestSequence - previousHighest
}

func (r *receptionStats) appendBlock(out []byte, ssrc uint32, now time.Time) []byte {
	expected := r.highestSequence - r.baseSequence + 1
	lost := int64(expected) - int64(r.received)
	lost = min(max(lost, -0x800000), 0x7fffff)
	expectedInterval := expected - r.expectedPrior
	receivedInterval := r.received - r.receivedPrior
	r.expectedPrior = expected
	r.receivedPrior = r.received
	var fraction uint8
	if expectedInterval > 0 && expectedInterval > receivedInterval {
		fraction = uint8(uint64(expectedInterval-receivedInterval) * 256 / uint64(expectedInterval))
	}
	var delaySinceReport uint32
	if !r.senderReportAt.IsZero() {
		delaySinceReport = uint32(now.Sub(r.senderReportAt).Seconds() * 65536)
	}
	out = binary.BigEndian.AppendUint32(out, ssrc)
	out = binary.BigEndian.AppendUint32(out, uint32(fraction)<<24|uint32(lost)&0xffffff)
	out = binary.BigEndian.AppendUint32(out, r.highestSequence)
	out = binary.BigEndian.AppendUint32(out, uint32(r.jitter))
	out = binary.BigEndian.AppendUint32(out, r.lastSenderReport)
	out = binary.BigEndian.AppendUint32(out, delaySinceReport)
	return out
}

func appendReceiverReport(out []byte, sender uint32, sources map[uint32]*receptionStats, now time.Time) []byte {
	start := len(out)
	out = append(out, make([]byte, 8)...)
	count := 0
	for ssrc, stats := range sources {
		if now.Sub(stats.lastPacketAt) > 5*time.Second {
			continue
		}
		out = stats.appendBlock(out, ssrc, now)
		count++
		if count == maxReportBlocks {
			break
		}
	}
	report := out[start:]
	report[0] = 0x80 | byte(count)
	report[1] = rtcpReceiverReport
	binary.BigEndian.PutUint16(report[2:], uint16(len(report)/4-1))
	binary.BigEndian.PutUint32(report[4:], sender)
	return out
}

// AVConference checks the first RTCP header before SRTCP authentication. With
// reduced-size RTCP disabled, only SR, RR or APP may lead a datagram; a bare FIR
// is rejected (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID
// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
// __RTCPParseVCPacket 0x1c0ebf404..0x1c0ebf53c,
// _RTCPReducedSizePackets 0x1c0eb9db4..0x1c0eb9dbc; AVConference 2260.14.1,
// macOS 27.2 26B5101f, UUID EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
// __RTCPParseVCPacket 0x1c0539ae4..0x1c0539c1c,
// _RTCPReducedSizePackets 0x1c0534494..0x1c053449c).
func appendKeyframeRequest(out []byte, sender uint32, sources map[uint32]*receptionStats, now time.Time) []byte {
	out = appendReceiverReport(out, sender, sources, now)
	// AVConference RTPSendRTCP writes PT 192, length 1 and the sender SSRC when
	// the legacy FIR entry count is zero (AVConference 2235.63.5.2, macOS 27.0.1
	// 26A434, UUID 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// _RTPSendRTCP 0x1c0eba838..0x1c0eba870; AVConference 2260.14.1, macOS 27.2
	// 26B5101f, UUID EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// _RTPSendRTCP 0x1c0534f18..0x1c0534f50).
	out = append(out, 0x80, rtcpFullIntraRequest, 0, 1)
	return binary.BigEndian.AppendUint32(out, sender)
}

// iShareScreen sends the LTR acknowledgment as APP with a 32-bit value 5
// in the name slot followed by the picture identifier
// (iShareScreen e6db321, src/isharescreen/proxy/protocol/rtcp.py:81-100).
func appendReferenceAcknowledgment(out []byte, sender uint32, order uint16) []byte {
	out = append(out, 0x80, rtcpApplication, 0, 3)
	out = binary.BigEndian.AppendUint32(out, sender)
	out = binary.BigEndian.AppendUint32(out, 5)
	return binary.BigEndian.AppendUint32(out, uint32(order))
}

func rtcpPackets(compound []byte, fn func(packet []byte)) {
	for len(compound) >= 8 {
		length := 4 * (int(binary.BigEndian.Uint16(compound[2:])) + 1)
		if length > len(compound) {
			return
		}
		fn(compound[:length])
		compound = compound[length:]
	}
}

func senderReports(compound []byte, fn func(ssrc uint32, ntpMiddle uint32, timestamp uint32)) {
	rtcpPackets(compound, func(packet []byte) {
		if packet[1] == rtcpSenderReport && len(packet) >= 28 {
			fn(binary.BigEndian.Uint32(packet[4:]), binary.BigEndian.Uint32(packet[10:]), binary.BigEndian.Uint32(packet[16:]))
		}
	})
}

type senderClock struct {
	reports []clockReport
}

type clockReport struct {
	ssrc      uint32
	timestamp uint32
	at        int64
}

func (c *senderClock) observe(ssrc uint32, timestamp uint32, at int64) {
	c.reports = slices.DeleteFunc(c.reports, func(report clockReport) bool {
		return at-report.at > int64(senderClockWindow)
	})
	c.reports = append(c.reports, clockReport{ssrc: ssrc, timestamp: timestamp, at: at})
}

func (c *senderClock) localTime(base uint32, bands int, timestamp uint32) (local int64, ok bool) {
	for _, report := range c.reports {
		if report.ssrc-base >= uint32(bands) {
			continue
		}
		estimate := report.at - rtpDuration(int64(int32(report.timestamp-timestamp)))
		if !ok || estimate < local {
			local = estimate
			ok = true
		}
	}
	return
}

type rateWindowSlot struct {
	ssrc   uint32
	window *rateLossWindow
}

type rateFeedback struct {
	epoch               time.Time
	haveSample          bool
	sampleTimestamp     uint32
	sampleArrival       time.Time
	sampleReceived      uint32
	received            uint32
	delay               owrdEstimator
	congestionOWRDFloor float64
	advisoryBurstFloor  uint32
	congestionActive    bool
	sequences           map[uint32]*rateLossWindow
	seqCache            [4]rateWindowSlot
	videoArrived        bool
	lossStreak          int
}

type rateLossGap struct {
	start uint16
	count uint32
	at    time.Duration
}

type rateLossWindow struct {
	highest uint16
	gaps    [maxRateLossGaps]rateLossGap
	gapLen  int
	extra   []rateLossGap
}

func (w *rateLossWindow) appendGap(gap rateLossGap) {
	if gap.count == 0 {
		return
	}
	if w.gapLen < maxRateLossGaps {
		w.gaps[w.gapLen] = gap
		w.gapLen++
		return
	}
	if len(w.extra) < maxRateLossExtraGaps {
		w.extra = append(w.extra, gap)
	}
}

func (w *rateLossWindow) record(sequence uint16, arrival time.Duration) {
	if sequenceNewer(sequence, w.highest) {
		if missed := uint32(sequence-w.highest) - 1; missed > 0 {
			w.appendGap(rateLossGap{start: w.highest + 1, count: missed, at: arrival})
		}
		w.highest = sequence
		return
	}
	for i := 0; i < w.gapLen; i++ {
		gap := w.gaps[i]
		offset := uint32(sequence - gap.start)
		if offset >= gap.count {
			continue
		}
		switch {
		case gap.count == 1:
			copy(w.gaps[i:], w.gaps[i+1:w.gapLen])
			w.gapLen--
		case offset == 0:
			w.gaps[i] = rateLossGap{start: gap.start + 1, count: gap.count - 1, at: gap.at}
		case offset == gap.count-1:
			w.gaps[i].count--
		default:
			rightCount := gap.count - offset - 1
			w.gaps[i].count = offset
			w.appendGap(rateLossGap{
				start: sequence + 1,
				count: rightCount,
				at:    gap.at,
			})
		}
		return
	}
	for i := 0; i < len(w.extra); i++ {
		gap := w.extra[i]
		offset := uint32(sequence - gap.start)
		if offset >= gap.count {
			continue
		}
		switch {
		case gap.count == 1:
			copy(w.extra[i:], w.extra[i+1:])
			w.extra = w.extra[:len(w.extra)-1]
		case offset == 0:
			w.extra[i] = rateLossGap{start: gap.start + 1, count: gap.count - 1, at: gap.at}
		case offset == gap.count-1:
			w.extra[i].count--
		default:
			rightCount := gap.count - offset - 1
			w.extra[i].count = offset
			w.appendGap(rateLossGap{
				start: sequence + 1,
				count: rightCount,
				at:    gap.at,
			})
		}
		return
	}
}

func (w *rateLossWindow) hasPendingGaps() bool {
	return w.gapLen > 0 || len(w.extra) > 0
}

func (w *rateLossWindow) takeBurst(now time.Duration, grace time.Duration) uint32 {
	var burst uint32
	kept := 0
	for i := 0; i < w.gapLen; i++ {
		gap := w.gaps[i]
		if now-gap.at < grace {
			w.gaps[kept] = gap
			kept++
			continue
		}
		burst = max(burst, gap.count)
	}
	w.gapLen = kept
	keptExtra := 0
	for i := 0; i < len(w.extra); i++ {
		gap := w.extra[i]
		if now-gap.at < grace {
			if w.gapLen < maxRateLossGaps {
				w.gaps[w.gapLen] = gap
				w.gapLen++
			} else {
				w.extra[keptExtra] = gap
				keptExtra++
			}
			continue
		}
		burst = max(burst, gap.count)
	}
	w.extra = w.extra[:keptExtra]
	if len(w.extra) == 0 && cap(w.extra) > maxRateLossGaps {
		w.extra = nil
	}
	return burst
}

func newRateFeedback(now time.Time) rateFeedback {
	return rateFeedback{epoch: now, sequences: make(map[uint32]*rateLossWindow)}
}

func (f *rateFeedback) record(ssrc uint32, sequence uint16, timestamp uint32, arrival time.Time) {
	f.recordWithRecovery(ssrc, sequence, timestamp, arrival, false)
}

func (f *rateFeedback) recordWithRecovery(ssrc uint32, sequence uint16, timestamp uint32, arrival time.Time, recovered bool) {
	elapsed := arrival.Sub(f.epoch)
	slot := &f.seqCache[ssrc&3]
	window := slot.window
	if window != nil && slot.ssrc == ssrc {
		window.record(sequence, elapsed)
	} else if window = f.sequences[ssrc]; window != nil {
		slot.ssrc = ssrc
		slot.window = window
		window.record(sequence, elapsed)
	} else {
		if len(f.sequences) >= maxTrackedVideoSSRC {
			clear(f.sequences)
			clear(f.seqCache[:])
		}
		window = &rateLossWindow{highest: sequence}
		f.sequences[ssrc] = window
		slot.ssrc = ssrc
		slot.window = window
	}
	f.received++
	if recovered {
		// FEC/RTX-recovered packets clear rateLossWindow gaps and update
		// received counts, but MUST NOT feed the OWRD estimator or overwrite
		// clean arrival timestamps so late recovery never poisons Apple RCTL.
		return
	}
	if !f.haveSample || f.sampleTimestamp-timestamp > 0x7ffffffe {
		f.haveSample = true
		f.sampleTimestamp = timestamp
		f.sampleArrival = arrival
		f.sampleReceived = f.received
		f.delay.sample(timestamp, videoClockRate, elapsed.Seconds()*1000.0)
	}
}

func (f *rateFeedback) setCongestionOWRDFloor(floor time.Duration) {
	if floor <= 0 {
		f.congestionOWRDFloor = 0
		return
	}
	f.congestionOWRDFloor = floor.Seconds()
}

func (f *rateFeedback) setCongestionSignal(owrdFloor time.Duration, advisoryBurstFloor uint32, active bool) {
	f.setCongestionOWRDFloor(owrdFloor)
	if advisoryBurstFloor > 15 {
		advisoryBurstFloor = 15
	}
	f.advisoryBurstFloor = advisoryBurstFloor
	f.congestionActive = active && owrdFloor > 0
}

func (f *rateFeedback) effectiveOWRDSeconds() float64 {
	return max(f.delay.value, f.congestionOWRDFloor)
}

func (f *rateFeedback) restart() {
	*f = newRateFeedback(f.epoch)
}

func (f *rateFeedback) appendReport(out []byte, sender uint32, now time.Time) ([]byte, bool) {
	if !f.haveSample || !f.videoArrived {
		return out, false
	}
	if now.Sub(f.sampleArrival) > rateFeedbackStaleWindow {
		f.lossStreak = 0
		for _, window := range f.sequences {
			window.gapLen = 0
			window.extra = nil
		}
		if !f.congestionActive || f.congestionOWRDFloor <= 0 {
			return out, false
		}
	}
	// AVConference sendRateControlFeedback passes serializer configuration bytes
	// {2,1,1,1,0,0}, shifts the echo timestamp right by 8 when
	// _useLowPrecisionEchoTimeStamp is set, and counts the clock in 1024 ticks
	// per second. For echo=0x1234, loss=3, count=0x567, arrival=126, clock=129
	// and packed delay=1024 the serializer writes
	// 85000004123400000000007e0081040035670000 (AVConference 2235.63.5.2,
	// macOS 27.0.1 26A434, UUID 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// -[VCVideoStreamRateAdaptationFeedbackOnly sendRateControlFeedback] 0x1c1189ec8..0x1c118a2a0,
	// _VCMediaControlInfoSerializeWithData 0x1c13fc464..0x1c13fc780;
	// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
	// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// -[VCVideoStreamRateAdaptationFeedbackOnly sendRateControlFeedback] 0x1c0806670..0x1c0806a48,
	// _VCMediaControlInfoSerializeWithData 0x1c0a795a0..0x1c0a798bc).
	start := len(out)
	out = append(out, make([]byte, 32)...)
	report := out[start:]
	copy(report, []byte{0x80, rtcpApplication, 0, 7})
	binary.BigEndian.PutUint32(report[4:], sender)
	copy(report[8:], "RCTL")
	copy(report[12:], []byte{0x85, 0, 0, 4})
	binary.BigEndian.PutUint16(report[16:], uint16(f.sampleTimestamp>>8))
	sinceArrival := min(max(now.Sub(f.sampleArrival)/time.Millisecond, 0), math.MaxUint16)
	binary.BigEndian.PutUint16(report[22:], uint16(sinceArrival))
	clock := int64(now.Sub(f.epoch).Seconds() * 1024)
	binary.BigEndian.PutUint16(report[24:], uint16(clock))
	effectiveDelay := f.effectiveOWRDSeconds()
	binary.BigEndian.PutUint16(report[26:], uint16(min(saturatingUint32(effectiveDelay*8192), math.MaxUint16)))
	grace := rateLossReorderGrace
	if effectiveDelay > 0 {
		maxExtra := (maxRateLossReorderGrace - rateLossReorderGrace).Seconds()
		extra := time.Duration(min(effectiveDelay, maxExtra) * float64(time.Second))
		grace = min(rateLossReorderGrace+extra, maxRateLossReorderGrace)
	}
	var burstLoss uint32
	pendingGaps := false
	for _, window := range f.sequences {
		burstLoss = max(burstLoss, window.takeBurst(now.Sub(f.epoch), grace))
		if window.hasPendingGaps() {
			pendingGaps = true
		}
	}
	if burstLoss > 0 {
		f.lossStreak++
		if f.lossStreak == 1 && burstLoss > singleIntervalBurstLossCap {
			burstLoss = singleIntervalBurstLossCap
		}
	} else if !pendingGaps {
		f.lossStreak = 0
	}
	if f.advisoryBurstFloor > burstLoss {
		burstLoss = f.advisoryBurstFloor
	}
	binary.BigEndian.PutUint16(report[28:], uint16(min(burstLoss, 15)<<12|f.sampleReceived&0xfff))
	return out, true
}
