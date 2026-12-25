package media

import (
	"math/bits"
	"time"
)

const (
	// AVConference VCPayloadUtils returns 48000 Hz and 480 samples per frame
	// for payload 101, and the RemoteDesktopSystemAudio negotiator settings
	// use 2 channels (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID
	// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// +[VCPayloadUtils sampleRateForPayload:] 0x1c0eb35c4..0x1c0eb3638,
	// +[VCPayloadUtils codecSamplesPerFrameForPayload:blockSize:sampleRate:] 0x1c0eb38ac..0x1c0eb3908,
	// -[AVCMediaStreamNegotiatorSettingsRemoteDesktopSystemAudio audioChannelCount] 0x1c11b033c;
	// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
	// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// +[VCPayloadUtils sampleRateForPayload:] 0x1c052dca4..0x1c052dd18,
	// +[VCPayloadUtils codecSamplesPerFrameForPayload:blockSize:sampleRate:] 0x1c052df8c..0x1c052dfe8,
	// -[AVCMediaStreamNegotiatorSettingsRemoteDesktopSystemAudio audioChannelCount] 0x1c082ca88).
	audioSampleRate      = 48000
	audioChannels        = 2
	audioFramesPerPacket = 480
	audioFormatAACELD    = 0x61616365
)

var audioSpecificConfig = []byte{0xf8, 0xe6, 0x50, 0x00}

func audioMagicCookie(specificConfig []byte) []byte {
	decoderSpecific := append([]byte{0x05, byte(len(specificConfig))}, specificConfig...)
	decoderConfig := []byte{
		0x04, byte(13 + len(decoderSpecific)),
		0x40,
		0x15,
		0x00, 0x18, 0x00,
		0, 0, 0, 0,
		0, 0, 0, 0,
	}
	decoderConfig = append(decoderConfig, decoderSpecific...)
	cookie := []byte{0x03, byte(3 + len(decoderConfig)), 0x00, 0x01, 0x00}
	return append(cookie, decoderConfig...)
}

func audioFormat() AudioFormat {
	return AudioFormat{
		FormatID:            audioFormatAACELD,
		SampleRate:          audioSampleRate,
		Channels:            audioChannels,
		FramesPerPacket:     audioFramesPerPacket,
		AudioSpecificConfig: append([]byte(nil), audioSpecificConfig...),
		MagicCookie:         audioMagicCookie(audioSpecificConfig),
	}
}

type heldAudioPacket struct {
	packet  rtpPacket
	arrival time.Time
}

type audioReceiver struct {
	sink         Sink
	owrdDelay    func() time.Duration
	announced    bool
	ssrc         uint32
	haveSequence bool
	next         uint16
	held         [audioRingSize]heldAudioPacket
	occupied     uint64
	heldCount    int
	spare        [][]byte
	heldSince    time.Time
	timestamps   timestampExtender
	losses       uint64
	late         uint64
}

const (
	defaultAudioReorderWait = 45 * time.Millisecond
	minAudioReorderWait     = 18 * time.Millisecond
	maxAudioReorderWait     = 65 * time.Millisecond
	audioRingSize           = 64
	audioRingMask           = audioRingSize - 1
	maxHeldAudio            = 32
)

func (r *audioReceiver) reorderWait() time.Duration {
	if r.owrdDelay == nil {
		return defaultAudioReorderWait
	}
	owrd := r.owrdDelay()
	if owrd < 0 {
		return defaultAudioReorderWait
	}
	if owrd == 0 {
		return minAudioReorderWait
	}
	return min(max(minAudioReorderWait+owrd, minAudioReorderWait), maxAudioReorderWait)
}

func (r *audioReceiver) push(packet rtpPacket, arrival time.Time) {
	if packet.payloadType != payloadTypeAudio || len(packet.payload) == 0 {
		return
	}
	if r.haveSequence && packet.ssrc != r.ssrc {
		r.skip(arrival, true)
		r.haveSequence = false
		r.timestamps = timestampExtender{}
		r.announced = false
	}
	if !r.announced {
		r.announced = true
		r.sink.AudioFormat(audioFormat())
	}
	if !r.haveSequence {
		r.haveSequence = true
		r.ssrc = packet.ssrc
		r.next = packet.sequence
	}
	switch {
	case packet.sequence == r.next:
		r.deliver(packet, 0)
		r.drain(arrival)
	case sequenceNewer(packet.sequence, r.next):
		for r.occupied != 0 && uint16(packet.sequence-r.next) >= audioRingSize {
			r.skip(arrival, false)
		}
		if packet.sequence == r.next {
			r.deliver(packet, 0)
			r.drain(arrival)
			return
		}
		if !sequenceNewer(packet.sequence, r.next) {
			r.late++
			return
		}
		if uint16(packet.sequence-r.next) >= audioRingSize {
			r.deliver(packet, int(packet.sequence-r.next))
			return
		}
		idx := int(packet.sequence & audioRingMask)
		bit := uint64(1) << idx
		if r.occupied&bit != 0 {
			return
		}
		if r.occupied == 0 {
			r.heldSince = arrival
		}
		packet.payload = r.keep(packet.payload)
		r.held[idx] = heldAudioPacket{packet: packet, arrival: arrival}
		r.occupied |= bit
		r.heldCount++
		if r.heldCount > maxHeldAudio {
			r.skip(arrival, false)
		}
	default:
		r.late++
	}
}

func (r *audioReceiver) keep(payload []byte) []byte {
	var buf []byte
	if last := len(r.spare) - 1; last >= 0 {
		buf = r.spare[last]
		r.spare[last] = nil
		r.spare = r.spare[:last]
	}
	return append(buf[:0], payload...)
}

func (r *audioReceiver) recycle(payload []byte) {
	if len(r.spare) < maxHeldAudio && cap(payload) <= 4096 {
		r.spare = append(r.spare, payload[:0])
	}
}

func (r *audioReceiver) nextDeadline() time.Time {
	if r.occupied == 0 {
		return time.Time{}
	}
	return r.heldSince.Add(r.reorderWait())
}

func (r *audioReceiver) tick(now time.Time) {
	wait := r.reorderWait()
	for r.occupied != 0 && now.Sub(r.heldSince) >= wait {
		r.skip(now, false)
	}
}

func (r *audioReceiver) lowestHeldIndex() int {
	start := uint(r.next & audioRingMask)
	rot := bits.RotateLeft64(r.occupied, -int(start))
	return int((start + uint(bits.TrailingZeros64(rot))) & audioRingMask)
}

func (r *audioReceiver) earliestHeldArrival(fallback time.Time) time.Time {
	earliest := fallback
	first := true
	for mask := r.occupied; mask != 0; mask &= mask - 1 {
		idx := bits.TrailingZeros64(mask)
		arrival := r.held[idx].arrival
		if first || arrival.Before(earliest) {
			earliest = arrival
			first = false
		}
	}
	return earliest
}

func (r *audioReceiver) skip(now time.Time, all bool) {
	for r.occupied != 0 {
		idx := r.lowestHeldIndex()
		held := r.held[idx]
		r.held[idx] = heldAudioPacket{}
		r.occupied &^= uint64(1) << idx
		r.heldCount--
		r.deliver(held.packet, int(held.packet.sequence-r.next))
		r.recycle(held.packet.payload)
		r.drain(now)
		if !all {
			return
		}
	}
}

func (r *audioReceiver) drain(now time.Time) {
	for r.occupied != 0 {
		idx := int(r.next & audioRingMask)
		bit := uint64(1) << idx
		if r.occupied&bit == 0 {
			r.heldSince = r.earliestHeldArrival(now)
			return
		}
		held := r.held[idx]
		r.held[idx] = heldAudioPacket{}
		r.occupied &^= bit
		r.heldCount--
		r.deliver(held.packet, 0)
		r.recycle(held.packet.payload)
	}
}

func (r *audioReceiver) deliver(packet rtpPacket, lost int) {
	r.next = packet.sequence + 1
	if lost > 0 {
		r.losses += uint64(lost)
	}
	r.sink.AudioPacket(AudioPacket{
		Data:      packet.payload,
		Timestamp: r.timestamps.extend(packet.timestamp),
		Lost:      lost,
	})
}
