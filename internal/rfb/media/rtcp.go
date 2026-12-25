package media

import (
	"encoding/binary"
	"math"
	"slices"
	"time"
)

const (
	rtcpFullIntraRequest       = 192
	rtcpSenderReport           = 200
	rtcpReceiverReport         = 201
	rtcpApplication            = 204
	rtcpPayloadFeedback        = 206
	rtcpPSFBFormatFIR          = 4
	rtcpPSFBFormatAFB          = 15
	rtcpAppleAFBFrameLoss      = 6
	maxReportBlocks            = 8
	senderClockWindow          = 30 * time.Second
	maxRateLossGaps            = 64
	maxRateLossExtraGaps       = 512
	rateLossReorderGrace       = 35 * time.Millisecond
	maxRateLossReorderGrace    = 95 * time.Millisecond
	rateFeedbackStaleWindow    = 250 * time.Millisecond
	singleIntervalBurstLossCap = 3
	defaultRTPPacketBytes      = 1200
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
	lastSenderReport uint32
	senderReportAt   time.Time
	lastPacketAt     time.Time
}

func (r *receptionStats) record(sequence uint16, timestamp uint32, clockRate float64, arrival time.Time) uint32 {
	r.lastPacketAt = arrival
	if !r.started {
		r.started = true
		r.epoch = arrival
		r.baseSequence = uint32(sequence)
		r.highestSequence = uint32(sequence)
		r.received = 1
		r.lastTransit = -float64(timestamp)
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
	transit := arrival.Sub(r.epoch).Seconds()*clockRate - float64(timestamp)
	difference := math.Abs(transit - r.lastTransit)
	r.lastTransit = transit
	if difference < clockRate*10 {
		r.jitter += (difference - r.jitter) / 16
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

// appendPSFBFIR appends an RFC 5104 §4.3.1.1 Payload-Specific Feedback Full
// Intra Request (PT=206, FMT=4) with a single FCI entry (20 bytes, 0-alloc).
// Per RFC 5104 §4.3.1.1, the common header media source SSRC MUST be 0 and the
// target media SSRC is encoded in the FCI entry.
func appendPSFBFIR(out []byte, senderSSRC uint32, targetSSRC uint32, seq uint8) []byte {
	out = append(out, 0x80|rtcpPSFBFormatFIR, rtcpPayloadFeedback, 0, 4)
	out = binary.BigEndian.AppendUint32(out, senderSSRC)
	out = binary.BigEndian.AppendUint32(out, 0)
	out = binary.BigEndian.AppendUint32(out, targetSSRC)
	return append(out, seq, 0, 0, 0)
}

// appendPSFBFIRCompound appends a compound RTCP Receiver Report followed by an
// RFC 5104 PSFB FIR packet so receivers that reject non-compound leading PSFB
// packets accept the datagram.
func appendPSFBFIRCompound(out []byte, senderSSRC uint32, sources map[uint32]*receptionStats, now time.Time, targetSSRC uint32, seq uint8) []byte {
	out = appendReceiverReport(out, senderSSRC, sources, now)
	return appendPSFBFIR(out, senderSSRC, targetSSRC, seq)
}

// appendPSFBAFB6 appends an RFC 4585 §6.4 Application Layer Feedback packet
// (PT=206, FMT=15) carrying the Apple AFB-6 frame-loss FCI payload (20 bytes,
// 0-alloc).
func appendPSFBAFB6(out []byte, senderSSRC uint32, mediaSSRC uint32, frameID uint32) []byte {
	out = append(out, 0x80|rtcpPSFBFormatAFB, rtcpPayloadFeedback, 0, 4)
	out = binary.BigEndian.AppendUint32(out, senderSSRC)
	out = binary.BigEndian.AppendUint32(out, mediaSSRC)
	out = binary.BigEndian.AppendUint32(out, rtcpAppleAFBFrameLoss)
	return binary.BigEndian.AppendUint32(out, frameID)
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
	epoch           time.Time
	haveSample      bool
	sampleTimestamp uint32
	sampleArrival   time.Time
	sampleReceived  uint32
	received        uint32
	receivedBytes   uint64
	delay           owrdEstimator
	bandwidth       bandwidthEstimator
	sequences       map[uint32]*rateLossWindow
	seqCache        [4]rateWindowSlot
	videoArrived    bool
	lossStreak      int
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

func (w *rateLossWindow) takeBurst(now time.Duration, grace time.Duration) uint32 {
	burst, _ := w.takeLoss(now, grace)
	return burst
}

func (w *rateLossWindow) takeLoss(now time.Duration, grace time.Duration) (burst uint32, totalLost uint32) {
	kept := 0
	for i := 0; i < w.gapLen; i++ {
		gap := w.gaps[i]
		if now-gap.at < grace {
			w.gaps[kept] = gap
			kept++
			continue
		}
		burst = max(burst, gap.count)
		totalLost += gap.count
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
		totalLost += gap.count
	}
	w.extra = w.extra[:keptExtra]
	if len(w.extra) == 0 && cap(w.extra) > maxRateLossGaps {
		w.extra = nil
	}
	return burst, totalLost
}

func newRateFeedback(now time.Time) rateFeedback {
	return rateFeedback{
		epoch:     now,
		bandwidth: newBandwidthEstimator(minimumVideoBitrate, maximumVideoBitrate),
		sequences: make(map[uint32]*rateLossWindow),
	}
}

func (f *rateFeedback) configureBitrate(minBps, maxBps int64) {
	f.bandwidth.configure(minBps, maxBps)
}

func (f *rateFeedback) record(ssrc uint32, sequence uint16, timestamp uint32, arrival time.Time) {
	f.recordWithBytes(ssrc, sequence, timestamp, defaultRTPPacketBytes, arrival)
}

func (f *rateFeedback) recordWithBytes(ssrc uint32, sequence uint16, timestamp uint32, bytes int, arrival time.Time) {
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
	if bytes > 0 {
		f.receivedBytes += uint64(bytes)
	}
	f.bandwidth.observePacket(bytes, elapsed)
	if !f.haveSample || f.sampleTimestamp-timestamp > 0x7ffffffe {
		f.haveSample = true
		f.sampleTimestamp = timestamp
		f.sampleArrival = arrival
		f.sampleReceived = f.received
		f.delay.sample(timestamp, videoClockRate, elapsed.Seconds()*1000.0)
	}
}

func (f *rateFeedback) restart() {
	minKbps, maxKbps := f.bandwidth.minKbps, f.bandwidth.maxKbps
	*f = newRateFeedback(f.epoch)
	if minKbps > 0 && maxKbps >= minKbps {
		f.bandwidth.configureKbps(minKbps, maxKbps)
	}
}

func (f *rateFeedback) appendReport(out []byte, sender uint32, now time.Time) ([]byte, bool) {
	if !f.haveSample || !f.videoArrived {
		return out, false
	}
	if now.Sub(f.sampleArrival) > rateFeedbackStaleWindow {
		f.lossStreak = 0
		f.bandwidth.onStale()
		for _, window := range f.sequences {
			window.gapLen = 0
			window.extra = nil
		}
		return out, false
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
	elapsed := now.Sub(f.epoch)
	grace := rateLossReorderGrace
	if f.delay.value > 0 {
		maxExtra := (maxRateLossReorderGrace - rateLossReorderGrace).Seconds()
		extra := time.Duration(min(f.delay.value, maxExtra) * float64(time.Second))
		grace = min(rateLossReorderGrace+extra, maxRateLossReorderGrace)
	}
	var burstLoss uint32
	var totalLost uint32
	for _, window := range f.sequences {
		b, lost := window.takeLoss(elapsed, grace)
		burstLoss = max(burstLoss, b)
		totalLost += lost
	}
	if burstLoss > 0 {
		f.lossStreak++
		if f.lossStreak == 1 && burstLoss > singleIntervalBurstLossCap {
			burstLoss = singleIntervalBurstLossCap
		}
	} else {
		f.lossStreak = 0
	}
	bwKbps := f.bandwidth.update(elapsed, burstLoss, totalLost, f.delay.value)
	queueTarget := receiveQueueTarget(f.delay.value, burstLoss)

	var zero [32]byte
	start := len(out)
	out = append(out, zero[:]...)
	report := out[start:]
	report[0], report[1], report[2], report[3] = 0x80, rtcpApplication, 0, 7
	binary.BigEndian.PutUint32(report[4:], sender)
	report[8], report[9], report[10], report[11] = 'R', 'C', 'T', 'L'
	report[12], report[13], report[14], report[15] = 0x85, queueTarget, 0, 4
	binary.BigEndian.PutUint16(report[16:], uint16(f.sampleTimestamp>>8))
	binary.BigEndian.PutUint16(report[18:], uint16(f.receivedBytes>>10))
	sinceArrival := min(max(now.Sub(f.sampleArrival)/time.Millisecond, 0), math.MaxUint16)
	binary.BigEndian.PutUint16(report[22:], uint16(sinceArrival))
	clock := int64(elapsed.Seconds() * 1024)
	binary.BigEndian.PutUint16(report[24:], uint16(clock))
	binary.BigEndian.PutUint16(report[26:], uint16(min(saturatingUint32(f.delay.value*8192), math.MaxUint16)))
	binary.BigEndian.PutUint16(report[28:], uint16(min(burstLoss, 15)<<12|f.sampleReceived&0xfff))
	binary.BigEndian.PutUint16(report[30:], bwKbps)
	return out, true
}
