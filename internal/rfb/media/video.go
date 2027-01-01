package media

import (
	"bytes"
	"math"
	"slices"
	"sync"
	"time"
)

const (
	videoClockRate       = 24000
	maxHeldUnits         = 64
	decodeOrderWait      = 180 * time.Millisecond
	frameCompleteWait    = 220 * time.Millisecond
	maxFrameCompleteWait = 300 * time.Millisecond
	maxTrackedVideoSSRC  = 16
	frameStepWindow      = 120
	// In AVConference video jitter-buffer mode 2, the minimum and maximum
	// queue sizes default to 0.1 s and 0.5 s, and the video player's average
	// decode time defaults to 1/60 s; VCDefaults can override each default
	// (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID
	// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// _VCVideoJitterBuffer_UpdateMode 0x1c0e43644..0x1c0e43764,
	// _VCVideoPlayer_UpdateJitterBufferMode 0x1c0f08f84..0x1c0f08fa0;
	// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
	// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// _VCVideoJitterBuffer_UpdateMode 0x1c04bd9a4..0x1c04bdac4,
	// _VCVideoPlayer_UpdateJitterBufferMode 0x1c0583a14..0x1c0583a30).
	// Tuned for Wi-Fi with off-channel jitter (e.g. AWDL 65-95ms hops): keep a 110ms
	// floor so whole-link pauses do not falsely trigger loss, while bounding
	// tail-loss recovery to 220ms and keeping the RTP clock reset threshold at 500ms.
	// On single-band internet/Tailscale streams, once a strictly newer frame timestamp
	// arrives while an older packet is still missing, the link is actively delivering
	// packets rather than stalled. Start near 45ms on a clean link and use measured
	// OWRD/playout jitter to rise toward the previous 95ms reference and 150ms cap.
	minReorderWait                   = 110 * time.Millisecond
	maxReorderWait                   = 220 * time.Millisecond
	minAdaptiveSingleBandReorderWait = 45 * time.Millisecond
	newerSingleBandReorderWait       = 95 * time.Millisecond
	maxAdaptiveSingleBandReorderWait = 150 * time.Millisecond
	clockResetThreshold              = 500 * time.Millisecond
	displayAllowance                 = time.Second / 60
	playoutClockWindow               = 2 * time.Second
	playoutSlewDivisor               = 10
	playoutQuantile                  = 0.9
	playoutAllowance                 = 4 * time.Millisecond
	maxPooledUnitBuffers             = 48
	maxPooledUnitBytes               = 4 << 20
	largePooledUnitBytes             = 512 << 10
	maxLargePooledUnitBuffers        = 4
)

type depacketizerSlot struct {
	ssrc         uint32
	depacketizer *ssrcDepacketizer
}

type videoAssembler struct {
	codec        Codec
	bands        int
	decodeOrders bool
	sink         Sink
	clock        *senderClock
	epoch        time.Time
	onLoss       func()
	owrdDelay    func() time.Duration
	nextKeyframe func(now int64) int64
	deliverOut   func(videoOutput)
	onSync       func()
	deferFlush   bool
	immediate    bool

	depacketizers     map[uint32]*ssrcDepacketizer
	depacketizerCache [4]depacketizerSlot
	inDepacketize     bool
	pendingReset      bool

	expectedBase  uint32
	haveExpected  bool
	width         int
	height        int
	base          uint32
	awaitingSync  bool
	recovering    bool
	nextOrder     uint16
	held          []accessUnit
	hasStalled    bool
	stalledSince  int64
	parameterSets [][]byte
	timestamps    timestampExtender
	formatPending bool

	frameID        int64
	frameActive    bool
	frameTimestamp uint32
	frameBands     uint32
	frameStartedAt int64
	frameSteps     [frameStepWindow]int64
	frameStepCount int
	frameStepNext  int
	framePeriod    int64
	discontinuity  bool
	err            error

	acknowledgesReferences bool
	acknowledgment         uint16
	acknowledgmentPending  bool

	anchored        bool
	anchorAt        int64
	anchorTimestamp int64
	targetAnchorAt  int64
	clockTimestamp  int64
	outbox          []videoOutput
	unitPoolMu      sync.Mutex
	unitPool        [][]byte
	playoutDelay    int64
	offsets         []int64
	hasWindow       bool
	windowSince     int64

	now      int64
	received uint64
	units    uint64
	frames   uint64
	losses   uint64
	late     uint64
}

type videoOutput struct {
	format *VideoFormat
	unit   VideoAccessUnit
	due    int64
}

func newVideoAssembler(codec Codec, bands int, immediate bool, sink Sink, clock *senderClock, onLoss func()) *videoAssembler {
	return &videoAssembler{
		codec:         codec,
		bands:         bands,
		decodeOrders:  bands > 1,
		sink:          sink,
		clock:         clock,
		onLoss:        onLoss,
		immediate:     immediate,
		depacketizers: make(map[uint32]*ssrcDepacketizer),
		awaitingSync:  true,
	}
}

func (a *videoAssembler) toTime(ns int64) time.Time {
	if a.epoch.IsZero() {
		return time.Unix(0, ns)
	}
	return a.epoch.Add(time.Duration(ns))
}

func (a *videoAssembler) expectAnswer(answer *Answer) {
	if a.haveExpected && (answer.SSRC != a.expectedBase || answer.Width != a.width || answer.Height != a.height) {
		a.resetStream()
		a.recovering = false
		for _, dep := range a.depacketizers {
			if dep != nil && dep.nalUnits != nil {
				a.recycleUnitBuffer(dep.nalUnits)
				dep.nalUnits = nil
			}
		}
		clear(a.depacketizers)
		clear(a.depacketizerCache[:])
		a.timestamps = timestampExtender{}
		a.frameID = 0
		a.frameTimestamp = 0
		a.frameStepCount = 0
		a.frameStepNext = 0
		a.framePeriod = 0
		a.formatPending = true
		a.flush(math.MaxInt64)
		a.anchored = false
	}
	a.expectedBase = answer.SSRC
	a.haveExpected = true
	a.acknowledgesReferences = answer.LTRPEnabled && a.codec == CodecHEVC
	a.width = answer.Width
	a.height = answer.Height
}

func (a *videoAssembler) currentParameterSets() [][]byte {
	return a.parameterSets
}

func (a *videoAssembler) takeUnitBuffer(minCap int) []byte {
	a.unitPoolMu.Lock()
	best := -1
	bestCap := 0
	for i, buf := range a.unitPool {
		if c := cap(buf); c >= minCap && (best < 0 || c < bestCap) {
			best = i
			bestCap = c
		}
	}
	if best >= 0 {
		buf := a.unitPool[best]
		last := len(a.unitPool) - 1
		a.unitPool[best] = a.unitPool[last]
		a.unitPool[last] = nil
		a.unitPool = a.unitPool[:last]
		a.unitPoolMu.Unlock()
		return buf[:0]
	}
	a.unitPoolMu.Unlock()
	if minCap > 0 {
		return make([]byte, 0, minCap)
	}
	return nil
}

func (a *videoAssembler) recycleUnitBuffer(buf []byte) {
	c := cap(buf)
	if c == 0 || c > maxPooledUnitBytes {
		return
	}
	a.unitPoolMu.Lock()
	isLarge := c > largePooledUnitBytes
	if isLarge {
		largeCount := 0
		for _, existing := range a.unitPool {
			if cap(existing) > largePooledUnitBytes {
				largeCount++
			}
		}
		if largeCount >= maxLargePooledUnitBuffers {
			a.unitPoolMu.Unlock()
			return
		}
	}
	if len(a.unitPool) < maxPooledUnitBuffers {
		a.unitPool = append(a.unitPool, buf[:0])
	} else {
		smallest := -1
		smallestCap := c
		for i, existing := range a.unitPool {
			ec := cap(existing)
			if (ec > largePooledUnitBytes) != isLarge {
				continue
			}
			if ec < smallestCap {
				smallest = i
				smallestCap = ec
			}
		}
		if smallest >= 0 {
			a.unitPool[smallest] = buf[:0]
		}
	}
	a.unitPoolMu.Unlock()
}

func (a *videoAssembler) push(packet rtpPacket, now int64) {
	a.now = now
	if a.haveExpected && packet.ssrc-a.expectedBase >= uint32(a.bands) {
		return
	}
	slot := &a.depacketizerCache[packet.ssrc&3]
	depacketizer := slot.depacketizer
	if depacketizer == nil || slot.ssrc != packet.ssrc {
		depacketizer = a.depacketizers[packet.ssrc]
		if depacketizer == nil {
			if len(a.depacketizers) >= maxTrackedVideoSSRC {
				a.forgetOldestSSRC()
			}
			depacketizer = newSSRCDepacketizer(a.codec, a.decodeOrders, packet.ssrc, a.accept)
			depacketizer.takeUnit = a.takeUnitBuffer
			depacketizer.knownParameterSets = a.currentParameterSets
			depacketizer.resetPending = &a.pendingReset
			depacketizer.lateCounter = &a.late
			a.depacketizers[packet.ssrc] = depacketizer
		}
		slot.ssrc = packet.ssrc
		slot.depacketizer = depacketizer
	}
	depacketizer.lastSeen = now
	a.inDepacketize = true
	depacketizer.push(packet, now)
	a.inDepacketize = false
	if a.pendingReset {
		a.applyPendingReset()
	}
	if !a.deferFlush {
		a.flush(now)
	}
}

func (a *videoAssembler) forgetOldestSSRC() {
	var oldest uint32
	var oldestTime int64
	first := true
	for ssrc, depacketizer := range a.depacketizers {
		if first || depacketizer.lastSeen < oldestTime {
			oldest = ssrc
			oldestTime = depacketizer.lastSeen
			first = false
		}
	}
	if first {
		return
	}
	if dep := a.depacketizers[oldest]; dep != nil && dep.nalUnits != nil {
		a.recycleUnitBuffer(dep.nalUnits)
		dep.nalUnits = nil
	}
	delete(a.depacketizers, oldest)
	slot := &a.depacketizerCache[oldest&3]
	if slot.ssrc == oldest {
		*slot = depacketizerSlot{}
	}
}

func (a *videoAssembler) tick(now int64) {
	a.now = now
	pendingGap := false
	for ssrc, depacketizer := range a.depacketizers {
		for {
			timestamp, since, newer, stalled := depacketizer.stalled()
			if !stalled {
				break
			}
			fastSkip := depacketizer.stalledOnDamagedWithNewer() || (a.bands == 1 && a.awaitingSync && depacketizer.stalledOnNonSyncWithNewer())
			if fastSkip || now >= a.giveUpAt(timestamp, since, newer) {
				a.inDepacketize = true
				depacketizer.giveUp(now)
				a.inDepacketize = false
				if a.pendingReset {
					a.applyPendingReset()
					break
				}
				continue
			}
			if a.inGroup(ssrc) {
				pendingGap = true
			}
			break
		}
		if a.pendingReset {
			break
		}
	}
	if !a.deferFlush {
		defer a.flush(now)
	}
	if !a.awaitingSync && a.decodeOrders && a.hasStalled && now-a.stalledSince >= int64(decodeOrderWait) {
		a.lose()
	}
	if !a.awaitingSync && a.frameActive {
		frameElapsed := now - a.frameStartedAt
		if frameElapsed >= int64(maxFrameCompleteWait) || (!pendingGap && frameElapsed >= int64(frameCompleteWait)) {
			a.lose()
		}
	}
}

func (a *videoAssembler) giveUpAt(timestamp uint32, since int64, newer bool) int64 {
	floor := since + int64(minReorderWait)
	limit := since + int64(maxReorderWait)
	if a.bands == 1 && newer {
		base := minAdaptiveSingleBandReorderWait
		if a.framePeriod > 0 {
			frameBase := min(2*time.Duration(rtpDuration(a.framePeriod)), 70*time.Millisecond)
			base = max(base, frameBase)
		}
		var extra time.Duration
		if a.owrdDelay != nil {
			if owrd := a.owrdDelay(); owrd > 0 {
				extra = max(extra, owrd*2)
			}
		}
		if a.playoutDelay > 0 {
			extra = max(extra, time.Duration(a.playoutDelay)*3/2)
		}
		wait := min(max(base+extra, minAdaptiveSingleBandReorderWait), maxAdaptiveSingleBandReorderWait)
		floor = since + int64(wait)
	}
	switch {
	case a.anchored && !a.immediate:
		return min(max(a.due(timestamp)+int64(displayAllowance), floor), limit)
	case newer:
		return floor
	default:
		return limit
	}
}

func (a *videoAssembler) due(timestamp uint32) int64 {
	extended := int64(timestamp)
	if a.timestamps.started {
		extended = a.timestamps.value + int64(int32(timestamp-a.timestamps.last))
	}
	return a.anchorAt + rtpDuration(extended-a.anchorTimestamp)
}

func rtpDuration(ticks int64) int64 {
	return ticks * int64(time.Millisecond) / (videoClockRate / 1000)
}

func (a *videoAssembler) flush(now int64) {
	sent := 0
	for _, output := range a.outbox {
		if output.format == nil && output.due > now {
			break
		}
		if a.deliverOut != nil {
			a.deliverOut(output)
		} else if output.format != nil {
			a.sink.VideoFormat(*output.format)
		} else {
			a.sink.VideoAccessUnit(output.unit)
			a.recycleUnitBuffer(output.unit.Data)
		}
		sent++
	}
	if sent > 0 {
		a.outbox = slices.Delete(a.outbox, 0, sent)
	}
}

func (a *videoAssembler) nextTick(now int64) (deadline int64, ok bool) {
	setMin := func(t int64) {
		if !ok || t < deadline {
			deadline = t
			ok = true
		}
	}
	if len(a.outbox) > 0 {
		if a.outbox[0].format != nil {
			setMin(now)
		} else {
			setMin(a.outbox[0].due)
		}
	}
	pendingGap := false
	for ssrc, depacketizer := range a.depacketizers {
		timestamp, since, newer, stalled := depacketizer.stalled()
		if !stalled {
			continue
		}
		if depacketizer.stalledOnDamagedWithNewer() || (a.bands == 1 && a.awaitingSync && depacketizer.stalledOnNonSyncWithNewer()) {
			setMin(now)
		} else {
			setMin(a.giveUpAt(timestamp, since, newer))
		}
		if a.inGroup(ssrc) {
			pendingGap = true
		}
	}
	if !a.awaitingSync && a.decodeOrders && a.hasStalled {
		setMin(a.stalledSince + int64(decodeOrderWait))
	}
	if !a.awaitingSync && a.frameActive {
		if pendingGap {
			setMin(a.frameStartedAt + int64(maxFrameCompleteWait))
		} else {
			setMin(a.frameStartedAt + int64(frameCompleteWait))
		}
	}
	if a.wantsKeyframe() {
		due := now + int64(receiveTick)
		if a.nextKeyframe != nil {
			if nextAt := a.nextKeyframe(now); nextAt > due {
				due = nextAt
			}
		}
		setMin(due)
	}
	return deadline, ok
}

func (a *videoAssembler) latePackets() uint64 {
	return a.late
}

func (a *videoAssembler) wantsKeyframe() bool {
	return a.awaitingSync && a.recovering
}

func (a *videoAssembler) applyPendingReset() {
	a.pendingReset = false
	for _, depacketizer := range a.depacketizers {
		depacketizer.reset()
	}
}

func (a *videoAssembler) requestSync() {
	a.awaitingSync = true
	a.recovering = true
	a.hasStalled = false
	a.stalledSince = 0
	// Preserve bounded a.held candidates (e.g., already-complete non-base bands
	// waiting for an incoming IDR base band) across soft loss; startChain filters
	// them by SSRC/timestamp/order and recycles stale entries.
	if !a.decodeOrders && len(a.held) > 0 {
		for _, held := range a.held {
			a.recycleUnitBuffer(held.data)
		}
		clear(a.held)
		a.held = a.held[:0]
	}
	a.frameActive = false
	a.frameBands = 0
	a.discontinuity = true
	a.acknowledgmentPending = false
}

func (a *videoAssembler) resetStream() {
	a.requestSync()
	for _, held := range a.held {
		a.recycleUnitBuffer(held.data)
	}
	clear(a.held)
	a.held = a.held[:0]
	if a.inDepacketize {
		a.pendingReset = true
		return
	}
	a.applyPendingReset()
}

func (a *videoAssembler) takeAcknowledgment() (uint16, bool) {
	pending := a.acknowledgmentPending
	a.acknowledgmentPending = false
	return a.acknowledgment, pending
}

func (a *videoAssembler) lose() {
	a.losses++
	a.requestSync()
	a.onLoss()
}

func (a *videoAssembler) inGroup(ssrc uint32) bool {
	return ssrc-a.base < uint32(a.bands)
}

func (a *videoAssembler) accept(unit accessUnit, damaged bool) {
	if a.pendingReset {
		a.recycleUnitBuffer(unit.data)
		return
	}
	a.received++
	if a.haveExpected && unit.ssrc-a.expectedBase >= uint32(a.bands) {
		a.recycleUnitBuffer(unit.data)
		return
	}
	if a.decodeOrders && unit.decodeOrder == decodeOrderAbsent {
		damaged = true
	}
	if damaged {
		a.recycleUnitBuffer(unit.data)
		if a.awaitingSync {
			a.recovering = true
		} else if a.inGroup(unit.ssrc) {
			a.lose()
		}
		return
	}
	if a.canStartChain(&unit) {
		a.startChain(unit)
		return
	}
	if unit.hasPicture && a.awaitingSync {
		a.recovering = true
	}
	if a.awaitingSync || !a.inGroup(unit.ssrc) {
		if !a.decodeOrders {
			a.recycleUnitBuffer(unit.data)
			return
		}
		a.hold(unit)
		return
	}
	if !a.decodeOrders {
		a.deliver(&unit)
		return
	}
	order := uint16(unit.decodeOrder)
	if order != a.nextOrder && !orderNewer(order, a.nextOrder) {
		a.recycleUnitBuffer(unit.data)
		return
	}
	if order == a.nextOrder {
		a.nextOrder++
		a.deliver(&unit)
		if a.awaitingSync || a.err != nil {
			return
		}
		if len(a.held) > 0 {
			a.hasStalled = true
			a.stalledSince = a.now
			a.release()
		} else {
			a.hasStalled = false
			a.stalledSince = 0
		}
		return
	}
	a.hold(unit)
	a.release()
}

func orderNewer(a, b uint16) bool {
	return a != b && a-b < 0x8000
}

func (a *videoAssembler) canStartChain(unit *accessUnit) bool {
	if !unit.sync {
		return false
	}
	if a.decodeOrders && a.haveExpected && unit.ssrc != a.expectedBase {
		return false
	}
	if a.awaitingSync || !a.inGroup(unit.ssrc) {
		return true
	}
	if a.decodeOrders && (!a.frameActive || unit.timestamp != a.frameTimestamp) {
		order := uint16(unit.decodeOrder)
		if a.frameActive && order == a.nextOrder {
			return true
		}
		return orderNewer(order, a.nextOrder)
	}
	return false
}

func (a *videoAssembler) startChain(unit accessUnit) {
	a.frameActive = false
	a.frameBands = 0
	a.discontinuity = true
	if a.haveExpected && unit.ssrc-a.expectedBase < uint32(a.bands) {
		a.base = a.expectedBase
	} else {
		a.base = unit.ssrc
	}
	wasAwaitingSync := a.awaitingSync
	a.awaitingSync = false
	a.recovering = false
	a.hasStalled = false
	a.stalledSince = 0
	if wasAwaitingSync && a.onSync != nil {
		a.onSync()
	}
	if !a.decodeOrders {
		for _, held := range a.held {
			a.recycleUnitBuffer(held.data)
		}
		clear(a.held)
		a.held = a.held[:0]
		a.deliver(&unit)
		return
	}
	origin := uint16(unit.decodeOrder)
	kept := a.held[:0]
	for _, held := range a.held {
		if a.inGroup(held.ssrc) &&
			orderNewer(uint16(held.decodeOrder), origin) &&
			(held.timestamp == unit.timestamp || timestampNewer(held.timestamp, unit.timestamp)) {
			kept = append(kept, held)
		} else {
			a.recycleUnitBuffer(held.data)
		}
	}
	clear(a.held[len(kept):])
	a.held = kept
	a.nextOrder = origin + 1
	a.deliver(&unit)
	if a.awaitingSync || a.err != nil {
		return
	}
	a.release()
}

func (a *videoAssembler) hold(unit accessUnit) {
	if slices.ContainsFunc(a.held, func(held accessUnit) bool {
		return held.ssrc == unit.ssrc && held.decodeOrder == unit.decodeOrder && held.timestamp == unit.timestamp
	}) {
		a.recycleUnitBuffer(unit.data)
		return
	}
	if len(a.held) >= maxHeldUnits {
		if !a.awaitingSync && a.inGroup(unit.ssrc) {
			a.recycleUnitBuffer(unit.data)
			a.lose()
			return
		}
		evict := 0
		if idx := slices.IndexFunc(a.held, func(held accessUnit) bool {
			return !held.sync
		}); idx >= 0 {
			evict = idx
		}
		a.recycleUnitBuffer(a.held[evict].data)
		a.held = slices.Delete(a.held, evict, evict+1)
	}
	a.held = append(a.held, unit)
}

func (a *videoAssembler) release() {
	progressed := false
	for {
		index := slices.IndexFunc(a.held, func(held accessUnit) bool {
			return a.inGroup(held.ssrc) && uint16(held.decodeOrder) == a.nextOrder
		})
		if index < 0 {
			break
		}
		unit := a.held[index]
		a.held = slices.Delete(a.held, index, index+1)
		a.nextOrder++
		progressed = true
		a.deliver(&unit)
		if a.awaitingSync || a.err != nil {
			return
		}
	}
	waiting := slices.ContainsFunc(a.held, func(held accessUnit) bool {
		return a.inGroup(held.ssrc)
	})
	if !waiting {
		a.hasStalled = false
		a.stalledSince = 0
	} else if progressed || !a.hasStalled {
		a.hasStalled = true
		a.stalledSince = a.now
	}
}

func (a *videoAssembler) deliver(unit *accessUnit) {
	if a.err != nil {
		a.recycleUnitBuffer(unit.data)
		return
	}
	if len(unit.parameterSets) > 0 && !slices.EqualFunc(unit.parameterSets, a.parameterSets, bytes.Equal) {
		a.parameterSets = unit.parameterSets
		a.formatPending = true
	}
	if a.formatPending && len(a.parameterSets) > 0 {
		color, err := parseColor(a.codec, a.parameterSets)
		if err != nil {
			a.recycleUnitBuffer(unit.data)
			a.err = err
			return
		}
		a.outbox = append(a.outbox, videoOutput{format: &VideoFormat{
			Codec:         a.codec,
			ParameterSets: a.parameterSets,
			Bands:         a.bands,
			Width:         a.width,
			Height:        a.height,
			Color:         color,
		}})
		a.formatPending = false
		a.frameActive = false
		a.frameBands = 0
		a.discontinuity = true
	}
	frameEnd, hasPicture := unit.frameEnd, unit.hasPicture
	if len(unit.data) == 0 || !hasPicture {
		a.recycleUnitBuffer(unit.data)
		return
	}
	if a.frameActive && unit.timestamp != a.frameTimestamp {
		a.recycleUnitBuffer(unit.data)
		a.lose()
		return
	}
	if !a.frameActive {
		if step := int64(int32(unit.timestamp - a.frameTimestamp)); a.frameID > 0 && step > 0 {
			a.frameSteps[a.frameStepNext] = step
			a.frameStepNext = (a.frameStepNext + 1) % frameStepWindow
			if a.frameStepCount < frameStepWindow {
				a.frameStepCount++
			}
			minStep := a.frameSteps[0]
			for i := 1; i < a.frameStepCount; i++ {
				if a.frameSteps[i] < minStep {
					minStep = a.frameSteps[i]
				}
			}
			a.framePeriod = minStep
		}
		a.frameID++
		a.frameActive = true
		a.frameTimestamp = unit.timestamp
		a.frameBands = 0
		a.frameStartedAt = a.now
	}
	band := int(unit.ssrc - a.base)
	a.frameBands |= 1 << band
	if band == 0 && a.decodeOrders && a.acknowledgesReferences {
		a.acknowledgment = uint16(unit.decodeOrder)
		a.acknowledgmentPending = true
	}
	frameEnd = frameEnd || a.bands == 1
	a.units++
	timestamp := a.timestamps.extend(unit.timestamp)
	due := a.now
	if !a.immediate {
		restarted := !a.anchored || timestamp < a.clockTimestamp && rtpDuration(a.clockTimestamp-timestamp) > int64(clockResetThreshold)
		if restarted {
			a.anchored = true
			a.anchorAt = a.now
			a.anchorTimestamp = timestamp
			a.targetAnchorAt = a.now
			a.clockTimestamp = timestamp
		} else if timestamp > a.clockTimestamp {
			limit := rtpDuration(timestamp-a.clockTimestamp) / playoutSlewDivisor
			a.anchorAt += max(-limit, min(a.targetAnchorAt-a.anchorAt, limit))
			a.clockTimestamp = timestamp
		}
		due = a.anchorAt + rtpDuration(timestamp-a.anchorTimestamp)
		if due-a.now > int64(clockResetThreshold) {
			a.anchorAt = a.now
			a.anchorTimestamp = timestamp
			a.targetAnchorAt = a.now
			a.clockTimestamp = timestamp
			due = a.now
			restarted = true
		}
		offset := a.now - rtpDuration(timestamp-a.anchorTimestamp)
		switch {
		case restarted:
			a.hasWindow, a.windowSince, a.offsets = false, 0, a.offsets[:0]
		case !a.hasWindow:
			a.hasWindow, a.windowSince, a.offsets = true, a.now, append(a.offsets[:0], offset)
		default:
			a.offsets = append(a.offsets, offset)
			if a.now-a.windowSince >= int64(playoutClockWindow) {
				slices.Sort(a.offsets)
				a.targetAnchorAt = a.offsets[int(float64(len(a.offsets)-1)*playoutQuantile)] + int64(playoutAllowance)
				a.windowSince, a.offsets = a.now, append(a.offsets[:0], offset)
			}
		}
	}
	a.playoutDelay = due - a.now
	var composedAt time.Time
	if a.clock != nil && a.framePeriod > 0 {
		if displayed, ok := a.clock.localTime(a.base, a.bands, unit.timestamp); ok {
			// Apple stamps a frame with the time ScreenCaptureKit gives for displaying it, one refresh
			// period after the vsync that composed it; the refresh period is the smallest timestamp
			// step between frames (observed on Mac14,3, macOS 27.0.1 26A434, at 30 and 60 Hz).
			composedAt = a.toTime(displayed - rtpDuration(a.framePeriod))
		}
	}
	a.outbox = append(a.outbox, videoOutput{due: due, unit: VideoAccessUnit{
		Data:          unit.data,
		Timestamp:     timestamp,
		ClockRate:     videoClockRate,
		FrameID:       a.frameID,
		DecodeOrder:   int64(unit.decodeOrder),
		FrameEnd:      frameEnd,
		ChangedBands:  a.frameBands,
		Discontinuity: a.discontinuity,
		Sync:          unit.sync,
		Band:          band,
		Bands:         a.bands,
		ReceivedAt:    a.toTime(unit.receivedAt),
		CompletedAt:   a.toTime(unit.completedAt),
		ComposedAt:    composedAt,
	}})
	a.discontinuity = false
	if frameEnd {
		a.frameActive = false
		a.frames++
	}
}
