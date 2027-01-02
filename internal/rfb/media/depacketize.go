package media

import (
	"bytes"
	"encoding/binary"
	"math/bits"
)

const (
	maxAccessUnitSize  = 32 << 20
	maxNALUnitsPerUnit = 4096
	initialHeldCap     = 256
	maxHeldPackets     = 16384
	hevcNALAggregation = 48
	hevcNALFragment    = 49
	hevcNALPACI        = 50
	h264NALSTAPA       = 24
	h264NALSTAPB       = 25
	h264NALFUA         = 28
	h264NALFUB         = 29
	hevcNALVPS         = 32
	hevcNALSPS         = 33
	hevcNALPPS         = 34
	hevcNALAUD         = 35
	hevcNALFiller      = 38
	hevcNALPrefixSEI   = 39
	hevcNALSuffixSEI   = 40
	h264NALSPS         = 7
	h264NALPPS         = 8
	h264NALIDR         = 5
	h264NALSEI         = 6
	h264NALAUD         = 9
	h264NALFiller      = 12
	decodeOrderAbsent     = -1
	maxSparePackets       = 1024
	initialSparePacketCap = 1500
	maxResetSparePackets  = 64
	maxPFrameTargetCap    = 256 << 10
)

type accessUnit struct {
	ssrc          uint32
	timestamp     uint32
	decodeOrder   int
	data          []byte
	parameterSets [][]byte
	receivedAt    int64
	completedAt   int64
	sync          bool
	frameEnd      bool
	hasPicture    bool
}

func hevcNALType(nal []byte) int {
	return int(nal[0]>>1) & 0x3f
}

func nextNAL(data []byte) (nal []byte, rest []byte) {
	end := 4 + int(binary.BigEndian.Uint32(data))
	return data[4:end], data[end:]
}

func firstNALByte(header, body []byte) byte {
	if len(header) > 0 {
		return header[0]
	}
	return body[0]
}

func lastNALByte(header, body []byte) byte {
	if len(body) > 0 {
		return body[len(body)-1]
	}
	return header[len(header)-1]
}

func isParameterSetByte(codec Codec, first byte) bool {
	switch codec {
	case CodecHEVC:
		nalType := int(first>>1) & 0x3f
		return nalType == hevcNALVPS || nalType == hevcNALSPS || nalType == hevcNALPPS
	default:
		nalType := first & 0x1f
		return nalType == h264NALSPS || nalType == h264NALPPS
	}
}

func isDroppableNonVCLNAL(codec Codec, nalType int) bool {
	switch codec {
	case CodecHEVC:
		return nalType == hevcNALAUD || nalType == hevcNALFiller || nalType == hevcNALPrefixSEI || nalType == hevcNALSuffixSEI
	default:
		return nalType == h264NALSEI || nalType == h264NALAUD || nalType == h264NALFiller
	}
}

func isDroppableNonVCLByte(codec Codec, first byte) bool {
	switch codec {
	case CodecHEVC:
		return isDroppableNonVCLNAL(CodecHEVC, int(first>>1)&0x3f)
	default:
		return isDroppableNonVCLNAL(CodecH264, int(first&0x1f))
	}
}

func isDroppableNonVCLPayload(codec Codec, payload []byte, decodeOrders bool) bool {
	switch codec {
	case CodecHEVC:
		if len(payload) < 3 {
			return false
		}
		nalType := int(payload[0]>>1) & 0x3f
		switch {
		case nalType < hevcNALAggregation:
			return isDroppableNonVCLNAL(CodecHEVC, nalType)
		case nalType == hevcNALFragment:
			return isDroppableNonVCLNAL(CodecHEVC, int(payload[2]&0x3f))
		case nalType == hevcNALAggregation:
			body := payload[2:]
			if decodeOrders {
				if len(body) < 2 {
					return false
				}
				body = body[2:]
			}
			count := 0
			for len(body) > 0 {
				if len(body) < 2 {
					return false
				}
				size := int(binary.BigEndian.Uint16(body))
				if size == 0 || len(body) < 2+size {
					return false
				}
				if !isDroppableNonVCLByte(CodecHEVC, body[2]) {
					return false
				}
				count++
				body = body[2+size:]
			}
			return count > 0
		default:
			return false
		}
	default:
		if len(payload) == 0 {
			return false
		}
		nalType := int(payload[0] & 0x1f)
		switch {
		case nalType >= 1 && nalType <= 23:
			return isDroppableNonVCLNAL(CodecH264, nalType)
		case (nalType == h264NALFUA || nalType == h264NALFUB) && len(payload) >= 2:
			return isDroppableNonVCLNAL(CodecH264, int(payload[1]&0x1f))
		case nalType == h264NALSTAPA || nalType == h264NALSTAPB:
			body := payload[1:]
			if nalType == h264NALSTAPB {
				if len(body) < 2 {
					return false
				}
				body = body[2:]
			}
			count := 0
			for len(body) > 0 {
				if len(body) < 2 {
					return false
				}
				size := int(binary.BigEndian.Uint16(body))
				if size == 0 || len(body) < 2+size {
					return false
				}
				if !isDroppableNonVCLByte(CodecH264, body[2]) {
					return false
				}
				count++
				body = body[2+size:]
			}
			return count > 0
		default:
			return false
		}
	}
}

func isNonSyncVCLByte(codec Codec, first byte) bool {
	switch codec {
	case CodecHEVC:
		nalType := int(first>>1) & 0x3f
		return nalType < 32 && (nalType < 16 || nalType > 23)
	default:
		nalType := first & 0x1f
		return nalType >= 1 && nalType <= 4
	}
}

func isNonSyncVCLPayload(codec Codec, payload []byte) bool {
	switch codec {
	case CodecHEVC:
		if len(payload) < 3 {
			return false
		}
		nalType := int(payload[0]>>1) & 0x3f
		if nalType < hevcNALAggregation {
			return nalType < 32 && (nalType < 16 || nalType > 23)
		}
		if nalType == hevcNALFragment {
			fuType := int(payload[2] & 0x3f)
			return fuType < 32 && (fuType < 16 || fuType > 23)
		}
		return false
	default:
		if len(payload) == 0 {
			return false
		}
		nalType := payload[0] & 0x1f
		if nalType >= 1 && nalType <= 4 {
			return true
		}
		if (nalType == h264NALFUA || nalType == h264NALFUB) && len(payload) >= 2 {
			fuType := payload[1] & 0x1f
			return fuType >= 1 && fuType <= 4
		}
		return false
	}
}

type ssrcDepacketizer struct {
	codec        Codec
	decodeOrders bool
	ssrc         uint32

	started      bool
	nextSequence uint16
	held         []heldPacket
	heldBits     []uint64
	heldCount    int
	gapSince     int64
	newestHeld   uint32
	havePacket   bool
	lastPacketAt int64
	lastSeen     int64
	late         uint64
	lateCounter  *uint64
	spare        [][]byte

	unit            accessUnit
	haveUnit        bool
	haveParams      bool
	damaged         bool
	nalUnits        []byte
	paramBuf        []byte
	count           int
	fragmentStart   int
	inFragment      bool
	fragmentInParam bool
	fragmentNonVCL  bool
	avcC            [][]byte

	emit               func(unit accessUnit, damaged bool)
	takeUnit           func(minCap int) []byte
	knownParameterSets func() [][]byte
	resetPending       *bool
	targetCap          int
}

type heldPacket struct {
	packet  rtpPacket
	arrival int64
}

func newSSRCDepacketizer(codec Codec, decodeOrders bool, ssrc uint32, emit func(accessUnit, bool)) *ssrcDepacketizer {
	return &ssrcDepacketizer{
		codec:        codec,
		decodeOrders: decodeOrders,
		ssrc:         ssrc,
		emit:         emit,
	}
}

func (d *ssrcDepacketizer) ensureHeldCap(dist uint16) {
	need := int(dist) + 1
	if need <= len(d.held) {
		return
	}
	newCap := len(d.held)
	if newCap == 0 {
		newCap = initialHeldCap
	}
	for newCap < need && newCap < maxHeldPackets {
		newCap *= 2
	}
	if newCap == len(d.held) {
		return
	}
	newHeld := make([]heldPacket, newCap)
	newBits := make([]uint64, newCap/64)
	newMask := newCap - 1
	if d.heldCount > 0 {
		for wIdx, word := range d.heldBits {
			for word != 0 {
				bit := bits.TrailingZeros64(word)
				item := d.held[wIdx*64+bit]
				newIdx := int(item.packet.sequence) & newMask
				newHeld[newIdx] = item
				newBits[newIdx>>6] |= 1 << (newIdx & 63)
				word &= word - 1
			}
		}
	}
	d.held = newHeld
	d.heldBits = newBits
}

func (d *ssrcDepacketizer) lowestHeldIndex() int {
	mask := len(d.held) - 1
	words := len(d.heldBits)
	wordMask := words - 1
	start := int(d.nextSequence) & mask
	startWord := start >> 6
	startBit := uint(start & 63)
	if w := d.heldBits[startWord] & (^uint64(0) << startBit); w != 0 {
		return startWord*64 + bits.TrailingZeros64(w)
	}
	for step := 1; step < words; step++ {
		wIdx := (startWord + step) & wordMask
		if w := d.heldBits[wIdx]; w != 0 {
			return wIdx*64 + bits.TrailingZeros64(w)
		}
	}
	if startBit > 0 {
		if w := d.heldBits[startWord] & ((uint64(1) << startBit) - 1); w != 0 {
			return startWord*64 + bits.TrailingZeros64(w)
		}
	}
	return -1
}

func (d *ssrcDepacketizer) earliestHeldArrival(fallback int64) int64 {
	earliest := fallback
	first := true
	for wIdx, word := range d.heldBits {
		for word != 0 {
			bit := bits.TrailingZeros64(word)
			arrival := d.held[wIdx*64+bit].arrival
			if first || arrival < earliest {
				earliest = arrival
				first = false
			}
			word &= word - 1
		}
	}
	return earliest
}

func (d *ssrcDepacketizer) noteLate() {
	d.late++
	if d.lateCounter != nil {
		*d.lateCounter++
	}
}

func (d *ssrcDepacketizer) push(packet rtpPacket, now int64) {
	if !d.started {
		d.started = true
		d.nextSequence = packet.sequence
	}
	if packet.sequence != d.nextSequence {
		if !sequenceNewer(packet.sequence, d.nextSequence) {
			d.noteLate()
			return
		}
		dist := uint16(packet.sequence - d.nextSequence)
		for dist >= maxHeldPackets && d.heldCount > 0 {
			d.skipGap(now)
			if (d.resetPending != nil && *d.resetPending) || !d.started {
				return
			}
			if packet.sequence == d.nextSequence {
				d.process(packet, now)
				d.nextSequence++
				d.drainHeld(now)
				return
			}
			if !sequenceNewer(packet.sequence, d.nextSequence) {
				d.noteLate()
				return
			}
			dist = uint16(packet.sequence - d.nextSequence)
		}
		if dist >= maxHeldPackets {
			d.damaged = true
			d.dropFragment()
			d.nextSequence = packet.sequence
			d.process(packet, now)
			d.nextSequence++
			return
		}
		d.ensureHeldCap(dist)
		idx := int(packet.sequence) & (len(d.held) - 1)
		wIdx := idx >> 6
		bitMask := uint64(1) << (idx & 63)
		if d.heldBits[wIdx]&bitMask != 0 {
			return
		}
		if d.heldCount == 0 {
			d.gapSince = now
			d.newestHeld = packet.timestamp
		} else if timestampNewer(packet.timestamp, d.newestHeld) {
			d.newestHeld = packet.timestamp
		}
		packet.payload = d.keep(packet.payload)
		d.held[idx] = heldPacket{packet: packet, arrival: now}
		d.heldBits[wIdx] |= bitMask
		d.heldCount++
		return
	}
	d.process(packet, now)
	d.nextSequence++
	d.drainHeld(now)
}

func (d *ssrcDepacketizer) keep(payload []byte) []byte {
	var buffer []byte
	if last := len(d.spare) - 1; last >= 0 {
		buffer = d.spare[last]
		d.spare[last] = nil
		d.spare = d.spare[:last]
	}
	if buffer == nil || cap(buffer) < len(payload) {
		buffer = make([]byte, 0, max(len(payload), initialSparePacketCap))
	}
	return append(buffer[:0], payload...)
}

func (d *ssrcDepacketizer) recycle(payload []byte) {
	if cap(payload) == 0 || cap(payload) > maxDatagram {
		return
	}
	if len(d.spare) < maxSparePackets {
		d.spare = append(d.spare, payload[:0])
	}
}

func (d *ssrcDepacketizer) stalled() (timestamp uint32, since int64, newer bool, ok bool) {
	switch {
	case d.heldCount > 0:
		if d.haveUnit {
			timestamp = d.unit.timestamp
		} else {
			timestamp = d.held[d.lowestHeldIndex()].packet.timestamp
		}
		return timestamp, d.gapSince, timestampNewer(d.newestHeld, timestamp), true
	case d.haveUnit:
		return d.unit.timestamp, d.lastPacketAt, false, true
	}
	return 0, 0, false, false
}

// stalledOnNonSyncWithNewer reports whether the depacketizer is stalled on a gap
// strictly bounded on BOTH sides by the same identified disposable non-sync AU
// (same timestamp in d.unit and lowest held packet), while a strictly newer frame
// is also buffered in d.held. Bounding both sides by the same AU guarantees the
// missing sequence number cannot be a delayed standalone IDR frame.
func (d *ssrcDepacketizer) stalledOnNonSyncWithNewer() bool {
	if d.heldCount == 0 || !d.haveUnit {
		return false
	}
	if d.unit.sync || d.haveParams || d.fragmentInParam {
		return false
	}
	if !timestampNewer(d.newestHeld, d.unit.timestamp) {
		return false
	}
	idx := d.lowestHeldIndex()
	if idx < 0 || d.held[idx].packet.timestamp != d.unit.timestamp {
		return false
	}
	if d.damaged {
		return true
	}
	if d.inFragment {
		if d.fragmentStart+4 >= len(d.nalUnits) {
			return false
		}
		return isNonSyncVCLByte(d.codec, d.nalUnits[d.fragmentStart+4])
	}
	return d.unit.hasPicture
}

func (d *ssrcDepacketizer) stalledOnDamagedWithNewer() bool {
	if d.heldCount == 0 || !d.haveUnit || !d.damaged {
		return false
	}
	if !timestampNewer(d.newestHeld, d.unit.timestamp) {
		return false
	}
	idx := d.lowestHeldIndex()
	return idx >= 0 && d.held[idx].packet.timestamp == d.unit.timestamp
}

func (d *ssrcDepacketizer) hasCompletePicture() bool {
	return d.haveUnit && !d.damaged && d.unit.hasPicture && d.unit.frameEnd && (!d.inFragment || d.fragmentNonVCL)
}

func (d *ssrcDepacketizer) giveUp(now int64) {
	if d.heldCount > 0 {
		d.skipGap(now)
		return
	}
	if d.haveUnit {
		if d.hasCompletePicture() {
			d.dropFragment()
			d.finish()
			return
		}
		d.damaged = true
		d.finish()
	}
}

func (d *ssrcDepacketizer) skipGap(now int64) {
	if d.heldCount == 0 {
		return
	}
	lowestPkt := d.held[d.lowestHeldIndex()].packet
	lowest := lowestPkt.sequence
	gap := uint16(lowest - d.nextSequence)
	if d.hasCompletePicture() {
		if lowestPkt.timestamp == d.unit.timestamp && isDroppableNonVCLPayload(d.codec, lowestPkt.payload, d.decodeOrders) {
			d.dropFragment()
			d.nextSequence = lowest
			d.drainHeld(now)
			return
		}
		if lowestPkt.timestamp != d.unit.timestamp {
			d.dropFragment()
			d.finish()
			if d.resetPending != nil && *d.resetPending {
				return
			}
			if gap > 1 {
				d.damaged = true
			}
			d.nextSequence = lowest
			d.drainHeld(now)
			return
		}
	}
	d.damaged = true
	d.dropFragment()
	d.nextSequence = lowest
	d.drainHeld(now)
}

func (d *ssrcDepacketizer) drainHeld(now int64) {
	if d.heldCount == 0 {
		return
	}
	mask := len(d.held) - 1
	for d.heldCount > 0 {
		if d.resetPending != nil && *d.resetPending {
			return
		}
		idx := int(d.nextSequence) & mask
		wIdx := idx >> 6
		bitMask := uint64(1) << (idx & 63)
		if d.heldBits[wIdx]&bitMask == 0 {
			d.gapSince = d.earliestHeldArrival(now)
			return
		}
		held := d.held[idx]
		d.held[idx] = heldPacket{}
		d.heldBits[wIdx] &^= bitMask
		d.heldCount--
		d.process(held.packet, held.arrival)
		d.recycle(held.packet.payload)
		d.nextSequence++
	}
}

func (d *ssrcDepacketizer) reset() {
	d.started = false
	d.nextSequence = 0
	if d.heldCount > 0 {
		for wIdx, word := range d.heldBits {
			for word != 0 {
				bit := bits.TrailingZeros64(word)
				idx := wIdx*64 + bit
				d.recycle(d.held[idx].packet.payload)
				d.held[idx] = heldPacket{}
				word &= word - 1
			}
			d.heldBits[wIdx] = 0
		}
		d.heldCount = 0
	}
	if len(d.held) > initialHeldCap {
		d.held = nil
		d.heldBits = nil
	}
	if len(d.spare) > maxResetSparePackets {
		clear(d.spare[maxResetSparePackets:])
		d.spare = d.spare[:maxResetSparePackets]
	}
	d.gapSince = 0
	d.havePacket = false
	d.lastPacketAt = 0
	d.haveUnit = false
	d.haveParams = false
	d.damaged = false
	d.inFragment = false
	d.fragmentInParam = false
	d.fragmentNonVCL = false
	d.nalUnits = d.nalUnits[:0]
	d.paramBuf = d.paramBuf[:0]
	d.count = 0
}

func (d *ssrcDepacketizer) process(packet rtpPacket, arrival int64) {
	if !d.havePacket || arrival > d.lastPacketAt {
		d.lastPacketAt = arrival
		d.havePacket = true
	}
	if d.haveUnit && d.unit.timestamp != packet.timestamp {
		d.finish()
		if d.resetPending != nil && *d.resetPending {
			return
		}
	}
	if !d.haveUnit {
		d.haveUnit = true
		d.unit = accessUnit{
			ssrc:        d.ssrc,
			timestamp:   packet.timestamp,
			decodeOrder: decodeOrderAbsent,
			receivedAt:  arrival,
			completedAt: arrival,
		}
	} else if arrival > d.unit.completedAt {
		d.unit.completedAt = arrival
	}
	var ok bool
	switch d.codec {
	case CodecHEVC:
		ok = d.processHEVC(packet.payload)
	default:
		ok = d.processH264(packet.payload)
	}
	if !ok {
		d.damaged = true
	}
	if packet.marker {
		d.finish()
	}
}

func (d *ssrcDepacketizer) finish() {
	if d.inFragment && d.fragmentNonVCL {
		d.dropFragment()
	}
	unit := d.unit
	haveUnit := d.haveUnit
	damaged := d.damaged || d.inFragment
	empty := d.count == 0
	if haveUnit && !damaged && !empty {
		d.copyNALUnits(&unit)
	}
	d.haveUnit = false
	d.haveParams = false
	d.damaged = false
	d.inFragment = false
	d.fragmentInParam = false
	d.fragmentNonVCL = false
	d.nalUnits = d.nalUnits[:0]
	d.paramBuf = d.paramBuf[:0]
	d.count = 0
	if !haveUnit || (empty && !damaged) {
		return
	}
	d.emit(unit, damaged)
}

func (d *ssrcDepacketizer) noteUnitSize(size int) {
	if size <= 0 {
		return
	}
	if size > maxPFrameTargetCap {
		size = maxPFrameTargetCap
	}
	if size > d.targetCap {
		d.targetCap = size
	} else {
		d.targetCap = (d.targetCap*15 + size) / 16
	}
}

func (d *ssrcDepacketizer) copyNALUnits(unit *accessUnit) {
	if d.haveParams {
		var existing [][]byte
		if d.knownParameterSets != nil {
			existing = d.knownParameterSets()
		}
		paramCount := 0
		paramsMatch := len(existing) > 0
		for rest := d.paramBuf; len(rest) > 0; {
			var nal []byte
			nal, rest = nextNAL(rest)
			if paramsMatch && (paramCount >= len(existing) || !bytes.Equal(nal, existing[paramCount])) {
				paramsMatch = false
			}
			paramCount++
		}
		if paramsMatch && paramCount == len(existing) {
			unit.parameterSets = existing
		} else if paramCount > 0 {
			unit.parameterSets = make([][]byte, 0, paramCount)
			for rest := d.paramBuf; len(rest) > 0; {
				var nal []byte
				nal, rest = nextNAL(rest)
				unit.parameterSets = append(unit.parameterSets, bytes.Clone(nal))
			}
		}
		if d.targetCap == 0 && len(d.nalUnits) > 0 {
			d.targetCap = min(max(len(d.nalUnits)/4, 16<<10), maxPFrameTargetCap)
		}
	} else {
		d.noteUnitSize(len(d.nalUnits))
	}
	if len(d.nalUnits) == 0 {
		return
	}
	if d.takeUnit != nil {
		unit.data = d.nalUnits
		d.nalUnits = d.takeUnit(d.targetCap)
		return
	}
	unit.data = bytes.Clone(d.nalUnits)
}

func (d *ssrcDepacketizer) setDecodeOrder(value uint16) {
	if d.unit.decodeOrder == decodeOrderAbsent {
		d.unit.decodeOrder = int(value)
	}
}

// With FLS EOD:1, VideoProcessing reads bit 1 of the last VCL NAL's
// control byte, ignoring non-VCL NALs such as suffix SEI (VideoProcessing
// 1395.65.1, macOS 27.0.1 26A434, UUID D87079FD-5315-32B1-8022-E6144A69A8EE,
// sub_1b50c8bc0 0x1b50c8bc0..0x1b50c8dc4, sub_1b50c95c4 0x1b50c987c..0x1b50c9894;
// VideoProcessing 1415.6.1, macOS 27.2 26B5101f, UUID
// A6FC3A01-8834-335F-A877-FDACE2E1AECC, sub_1cb6f1744 0x1cb6f1744..0x1cb6f1948,
// sub_1cb6f2148 0x1cb6f2400..0x1cb6f2418).
func (d *ssrcDepacketizer) noteNAL(first, last byte, length int) {
	switch d.codec {
	case CodecHEVC:
		nalType := int(first>>1) & 0x3f
		if nalType >= 16 && nalType <= 23 {
			d.unit.sync = true
		}
		if length >= 3 && nalType < 32 {
			d.unit.frameEnd = last&0x02 != 0
			d.unit.hasPicture = true
		}
	default:
		nalType := first & 0x1f
		if nalType == h264NALIDR {
			d.unit.sync = true
		}
		if length >= 2 && nalType >= 1 && nalType <= 5 {
			d.unit.frameEnd = last&0x02 != 0
			d.unit.hasPicture = true
		}
	}
}

func (d *ssrcDepacketizer) appendNAL(header []byte, body []byte) bool {
	length := len(header) + len(body)
	if length == 0 || d.count >= maxNALUnitsPerUnit || len(d.nalUnits)+len(d.paramBuf)+4+length > maxAccessUnitSize {
		return false
	}
	first := firstNALByte(header, body)
	if isParameterSetByte(d.codec, first) {
		d.paramBuf = binary.BigEndian.AppendUint32(d.paramBuf, uint32(length))
		d.paramBuf = append(d.paramBuf, header...)
		d.paramBuf = append(d.paramBuf, body...)
		d.count++
		d.haveParams = true
		return true
	}
	d.nalUnits = binary.BigEndian.AppendUint32(d.nalUnits, uint32(length))
	d.nalUnits = append(d.nalUnits, header...)
	d.nalUnits = append(d.nalUnits, body...)
	d.count++
	d.noteNAL(first, lastNALByte(header, body), length)
	return true
}

func (d *ssrcDepacketizer) startFragment(header ...byte) bool {
	d.dropFragment()
	if len(header) == 0 || d.count >= maxNALUnitsPerUnit || len(d.nalUnits)+len(d.paramBuf)+4+len(header) > maxAccessUnitSize {
		return false
	}
	if isParameterSetByte(d.codec, header[0]) {
		d.fragmentInParam = true
		d.fragmentNonVCL = false
		d.fragmentStart = len(d.paramBuf)
		d.paramBuf = append(d.paramBuf, 0, 0, 0, 0)
		d.paramBuf = append(d.paramBuf, header...)
	} else {
		d.fragmentInParam = false
		d.fragmentNonVCL = isDroppableNonVCLByte(d.codec, header[0])
		d.fragmentStart = len(d.nalUnits)
		d.nalUnits = append(d.nalUnits, 0, 0, 0, 0)
		d.nalUnits = append(d.nalUnits, header...)
	}
	d.inFragment = true
	return true
}

func (d *ssrcDepacketizer) continueFragment(body []byte, end bool) bool {
	if len(d.nalUnits)+len(d.paramBuf)+len(body) > maxAccessUnitSize {
		d.dropFragment()
		return false
	}
	if d.fragmentInParam {
		d.paramBuf = append(d.paramBuf, body...)
		if !end {
			return true
		}
		d.inFragment = false
		d.fragmentInParam = false
		length := len(d.paramBuf) - d.fragmentStart - 4
		if d.count >= maxNALUnitsPerUnit {
			d.paramBuf = d.paramBuf[:d.fragmentStart]
			return false
		}
		binary.BigEndian.PutUint32(d.paramBuf[d.fragmentStart:], uint32(length))
		d.count++
		d.haveParams = true
		return true
	}
	d.nalUnits = append(d.nalUnits, body...)
	if !end {
		return true
	}
	d.inFragment = false
	d.fragmentNonVCL = false
	length := len(d.nalUnits) - d.fragmentStart - 4
	if d.count >= maxNALUnitsPerUnit {
		d.nalUnits = d.nalUnits[:d.fragmentStart]
		return false
	}
	binary.BigEndian.PutUint32(d.nalUnits[d.fragmentStart:], uint32(length))
	d.count++
	nal := d.nalUnits[d.fragmentStart+4:]
	if len(nal) > 0 {
		d.noteNAL(nal[0], nal[len(nal)-1], len(nal))
	}
	return true
}

func (d *ssrcDepacketizer) dropFragment() {
	if d.inFragment {
		if d.fragmentInParam {
			d.paramBuf = d.paramBuf[:d.fragmentStart]
		} else {
			d.nalUnits = d.nalUnits[:d.fragmentStart]
		}
		d.inFragment = false
		d.fragmentInParam = false
		d.fragmentNonVCL = false
	}
}

func (d *ssrcDepacketizer) processHEVC(payload []byte) bool {
	if len(payload) < 3 {
		return false
	}
	header := payload[:2]
	nalType := int(payload[0]>>1) & 0x3f
	switch {
	case nalType < hevcNALAggregation:
		d.dropFragment()
		body := payload[2:]
		if d.decodeOrders {
			if len(body) < 2 {
				return false
			}
			d.setDecodeOrder(binary.BigEndian.Uint16(body))
			body = body[2:]
		}
		return d.appendNAL(header, body)
	case nalType == hevcNALAggregation:
		d.dropFragment()
		body := payload[2:]
		if d.decodeOrders {
			if len(body) < 2 {
				return false
			}
			d.setDecodeOrder(binary.BigEndian.Uint16(body))
			body = body[2:]
		}
		for len(body) > 0 {
			if len(body) < 2 {
				return false
			}
			size := int(binary.BigEndian.Uint16(body))
			if size == 0 || len(body) < 2+size {
				return false
			}
			if !d.appendNAL(nil, body[2:2+size]) {
				return false
			}
			body = body[2+size:]
		}
		return true
	case nalType == hevcNALFragment:
		fragmentHeader := payload[2]
		body := payload[3:]
		start := fragmentHeader&0x80 != 0
		end := fragmentHeader&0x40 != 0
		if d.decodeOrders {
			if len(body) < 2 {
				return false
			}
			if start {
				d.setDecodeOrder(binary.BigEndian.Uint16(body))
			}
			body = body[2:]
		}
		if start {
			if !d.startFragment(payload[0]&0x81|(fragmentHeader&0x3f)<<1, payload[1]) {
				return false
			}
		} else if !d.inFragment {
			return isDroppableNonVCLNAL(CodecHEVC, int(fragmentHeader&0x3f))
		}
		return d.continueFragment(body, end)
	default:
		return nalType == hevcNALPACI
	}
}

func (d *ssrcDepacketizer) processH264(payload []byte) bool {
	if len(payload) == 0 {
		return false
	}
	nalType := payload[0] & 0x1f
	switch {
	case nalType >= 1 && nalType <= 23:
		d.dropFragment()
		var found bool
		d.avcC, found = avcCParameterSets(payload, d.avcC[:0])
		if found {
			for _, set := range d.avcC {
				if !d.appendNAL(nil, set) {
					return false
				}
			}
			return true
		}
		return d.appendNAL(nil, payload)
	case nalType == h264NALSTAPA || nalType == h264NALSTAPB:
		d.dropFragment()
		body := payload[1:]
		if nalType == h264NALSTAPB {
			if len(body) < 2 {
				return false
			}
			d.setDecodeOrder(binary.BigEndian.Uint16(body))
			body = body[2:]
		}
		for len(body) > 0 {
			if len(body) < 2 {
				return false
			}
			size := int(binary.BigEndian.Uint16(body))
			if size == 0 || len(body) < 2+size {
				return false
			}
			item := body[2 : 2+size]
			body = body[2+size:]
			if item[0]&0x80 == 0 && item[0]&0x1f >= 1 && item[0]&0x1f <= 23 {
				if !d.appendNAL(nil, item) {
					return false
				}
				continue
			}
			d.avcC, _ = avcCParameterSets(item, d.avcC[:0])
			for _, set := range d.avcC {
				if !d.appendNAL(nil, set) {
					return false
				}
			}
		}
		return true
	case nalType == h264NALFUA || nalType == h264NALFUB:
		if len(payload) < 2 {
			return false
		}
		fragmentHeader := payload[1]
		body := payload[2:]
		start := fragmentHeader&0x80 != 0
		end := fragmentHeader&0x40 != 0
		if nalType == h264NALFUB {
			if len(body) < 2 {
				return false
			}
			d.setDecodeOrder(binary.BigEndian.Uint16(body))
			body = body[2:]
		}
		if start {
			if !d.startFragment(payload[0]&0xe0 | fragmentHeader&0x1f) {
				return false
			}
		} else if !d.inFragment {
			return isDroppableNonVCLNAL(CodecH264, int(fragmentHeader&0x1f))
		}
		return d.continueFragment(body, end)
	default:
		return false
	}
}

func avcCParameterSets(data []byte, sets [][]byte) ([][]byte, bool) {
	for {
		position := bytes.Index(data, []byte("avcC"))
		if position < 4 {
			if position < 0 {
				return sets, false
			}
			data = data[position+4:]
			continue
		}
		size := int(binary.BigEndian.Uint32(data[position-4:]))
		end := position - 4 + size
		if size >= 8 && end <= len(data) {
			var found bool
			sets, found = parseAVCDecoderConfiguration(data[position+4:end], sets)
			if found {
				return sets, true
			}
		}
		data = data[position+4:]
	}
}

func parseAVCDecoderConfiguration(record []byte, sets [][]byte) ([][]byte, bool) {
	if len(record) < 7 || record[0] != 1 {
		return sets, false
	}
	start := len(sets)
	position := 5
	readSets := func(count int, expectedType byte) bool {
		for range count {
			if position+2 > len(record) {
				return false
			}
			length := int(binary.BigEndian.Uint16(record[position:]))
			position += 2
			if length == 0 || position+length > len(record) || record[position]&0x1f != expectedType {
				return false
			}
			sets = append(sets, record[position:position+length])
			position += length
		}
		return true
	}
	spsCount := int(record[position] & 0x1f)
	position++
	if spsCount == 0 || !readSets(spsCount, h264NALSPS) || position >= len(record) {
		return sets[:start], false
	}
	ppsCount := int(record[position])
	position++
	if ppsCount == 0 || !readSets(ppsCount, h264NALPPS) {
		return sets[:start], false
	}
	return sets, true
}
