package media

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha1"
	"crypto/subtle"
	"encoding/binary"
	"hash"

	E "github.com/sagernet/sing/common/exceptions"
)

const (
	authTagLength     = 10
	sessionSaltLength = 14
	replayWindowWords = 64
	replayWindowSize  = replayWindowWords * 64
)

var (
	errAuthentication = E.New("media: SRTP authentication failed")
	errSRTPShort      = E.New("media: SRTP packet too short")
	errSRTPReplay     = E.New("media: SRTP packet is replayed or too old")
	errSRTCPShort     = E.New("media: SRTCP packet too short")
	errSRTCPReplay    = E.New("media: SRTCP packet is replayed or too old")
)

type sessionKeys struct {
	block    cipher.Block
	stream   *keyStream
	mac      hash.Hash
	saltHigh uint64
	saltLow  uint64
	iv       [aes.BlockSize]byte
	sum      [sha1.Size]byte
}

func deriveSessionKeys(master []byte, labelBase byte) *sessionKeys {
	masterBlock, _ := aes.NewCipher(master[:32])
	derive := func(label byte, length int) []byte {
		var iv [16]byte
		copy(iv[:], master[32:32+sessionSaltLength])
		iv[7] ^= label
		output := make([]byte, length)
		cipher.NewCTR(masterBlock, iv[:]).XORKeyStream(output, output)
		return output
	}
	keys := &sessionKeys{}
	keys.block, _ = aes.NewCipher(derive(labelBase, 32))
	keys.stream = newKeyStream(keys.block)
	keys.mac = hmac.New(sha1.New, derive(labelBase+1, 20))
	var salt [aes.BlockSize]byte
	copy(salt[:], derive(labelBase+2, sessionSaltLength))
	keys.saltHigh = binary.BigEndian.Uint64(salt[:8])
	keys.saltLow = binary.BigEndian.Uint64(salt[8:])
	return keys
}

func (k *sessionKeys) xorKeyStream(ssrc uint32, index uint64, data []byte) {
	binary.BigEndian.PutUint64(k.iv[:8], k.saltHigh^uint64(ssrc))
	binary.BigEndian.PutUint64(k.iv[8:], k.saltLow^(index<<16))
	if k.stream != nil {
		k.stream.xorKeyStream(&k.iv, data)
		return
	}
	cipher.NewCTR(k.block, k.iv[:]).XORKeyStream(data, data)
}

func (k *sessionKeys) tag(data []byte) []byte {
	k.mac.Reset()
	k.mac.Write(data)
	return k.mac.Sum(k.sum[:0])[:authTagLength]
}

func (k *sessionKeys) rtpTag(packet []byte, rollover uint32) []byte {
	k.mac.Reset()
	k.mac.Write(packet)
	binary.BigEndian.PutUint32(k.sum[:], rollover)
	k.mac.Write(k.sum[:4])
	return k.mac.Sum(k.sum[:0])[:authTagLength]
}

type replayState struct {
	started  bool
	highest  uint64
	lastSeen uint64
	window   [replayWindowWords]uint64
}

func (r *replayState) check(index uint64) bool {
	if !r.started || index > r.highest {
		return true
	}
	distance := r.highest - index
	if distance >= replayWindowSize {
		return false
	}
	return r.window[index/64%replayWindowWords]&(1<<(index%64)) == 0
}

func (r *replayState) accept(index uint64) {
	if !r.started {
		r.started = true
		r.highest = index
	} else if index > r.highest {
		shift := index - r.highest
		if shift >= replayWindowSize {
			clear(r.window[:])
		} else if shift > 1 {
			r.clearGap(r.highest+1, index-1)
		}
		r.highest = index
	}
	r.window[index/64%replayWindowWords] |= 1 << (index % 64)
}

// The window is indexed by absolute packet index modulo its size. When the
// window advances, only slots for skipped indexes need to be cleared.
func (r *replayState) clearGap(first, last uint64) {
	firstWord, lastWord := first/64, last/64
	firstMask := ^uint64(0) << (first % 64)
	lastMask := ^uint64(0) >> (63 - last%64)
	if firstWord == lastWord {
		r.window[firstWord%replayWindowWords] &^= firstMask & lastMask
		return
	}
	r.window[firstWord%replayWindowWords] &^= firstMask
	for word := firstWord + 1; word < lastWord; word++ {
		r.window[word%replayWindowWords] = 0
	}
	r.window[lastWord%replayWindowWords] &^= lastMask
}

func (r *replayState) estimateIndex(sequence uint16) uint64 {
	if !r.started {
		return uint64(sequence)
	}
	rollover := r.highest >> 16
	highestSequence := uint16(r.highest)
	if highestSequence < 0x8000 {
		if int(sequence)-int(highestSequence) > 0x8000 && rollover > 0 {
			rollover--
		}
	} else if int(highestSequence)-0x8000 > int(sequence) {
		rollover++
	}
	return rollover<<16 | uint64(sequence)
}

type srtpReplaySlot struct {
	ssrc   uint32
	replay *replayState
}

type srtpReceiver struct {
	keys        *sessionKeys
	replays     map[uint32]*replayState
	replayCache [4]srtpReplaySlot
	clock       uint64
}

func newSRTPReceiver(master []byte) *srtpReceiver {
	return &srtpReceiver{keys: deriveSessionKeys(master, 0), replays: make(map[uint32]*replayState)}
}

func (r *srtpReceiver) unprotect(datagram []byte) (rtpPacket, error) {
	if len(datagram) < 12+authTagLength {
		return rtpPacket{}, errSRTPShort
	}
	body := datagram[:len(datagram)-authTagLength]
	packet, err := parseRTPHeader(body)
	if err != nil {
		return rtpPacket{}, err
	}
	slot := &r.replayCache[packet.ssrc&3]
	replay := slot.replay
	if replay == nil || slot.ssrc != packet.ssrc {
		replay = r.replays[packet.ssrc]
		if replay != nil {
			slot.ssrc = packet.ssrc
			slot.replay = replay
		}
	}
	index := uint64(packet.sequence)
	if replay != nil {
		index = replay.estimateIndex(packet.sequence)
		if !replay.check(index) {
			return rtpPacket{}, errSRTPReplay
		}
	}
	if subtle.ConstantTimeCompare(r.keys.rtpTag(body, uint32(index>>16)), datagram[len(body):]) != 1 {
		return rtpPacket{}, errAuthentication
	}
	if replay == nil {
		if len(r.replays) >= maxTrackedVideoSSRC {
			var evictSSRC uint32
			var oldest uint64
			first := true
			for ssrc, state := range r.replays {
				if first || state.lastSeen < oldest {
					evictSSRC = ssrc
					oldest = state.lastSeen
					first = false
				}
			}
			if !first {
				delete(r.replays, evictSSRC)
				evictSlot := &r.replayCache[evictSSRC&3]
				if evictSlot.ssrc == evictSSRC {
					*evictSlot = srtpReplaySlot{}
				}
			}
		}
		replay = &replayState{}
		r.replays[packet.ssrc] = replay
		slot.ssrc = packet.ssrc
		slot.replay = replay
	}
	r.clock++
	replay.lastSeen = r.clock
	replay.accept(index)
	r.keys.xorKeyStream(packet.ssrc, index, body[packet.payloadOffset:])
	return parseRTPPayload(body, packet)
}

type srtcpReceiver struct {
	keys    *sessionKeys
	replays map[uint32]*replayState
	clock   uint64
}

func newSRTCPReceiver(master []byte) *srtcpReceiver {
	return &srtcpReceiver{keys: deriveSessionKeys(master, 3), replays: make(map[uint32]*replayState)}
}

func (r *srtcpReceiver) unprotect(datagram []byte) ([]byte, error) {
	if len(datagram) < 8+4+authTagLength {
		return nil, errSRTCPShort
	}
	end := len(datagram) - authTagLength
	if subtle.ConstantTimeCompare(r.keys.tag(datagram[:end]), datagram[end:]) != 1 {
		return nil, errAuthentication
	}
	ssrc := binary.BigEndian.Uint32(datagram[4:])
	word := binary.BigEndian.Uint32(datagram[end-4:])
	index := word & 0x7fffffff
	replay := r.replays[ssrc]
	if replay != nil && !replay.check(uint64(index)) {
		return nil, errSRTCPReplay
	}
	if replay == nil {
		if len(r.replays) >= maxTrackedVideoSSRC {
			var evictSSRC uint32
			var oldest uint64
			first := true
			for id, state := range r.replays {
				if first || state.lastSeen < oldest {
					evictSSRC = id
					oldest = state.lastSeen
					first = false
				}
			}
			if !first {
				delete(r.replays, evictSSRC)
			}
		}
		replay = &replayState{}
		r.replays[ssrc] = replay
	}
	r.clock++
	replay.lastSeen = r.clock
	replay.accept(uint64(index))
	packet := datagram[:end-4]
	if word&0x80000000 != 0 {
		r.keys.xorKeyStream(ssrc, uint64(index), packet[8:])
	}
	return packet, nil
}

type srtcpSender struct {
	keys  *sessionKeys
	index uint32
}

func newSRTCPSender(master []byte) *srtcpSender {
	return &srtcpSender{keys: deriveSessionKeys(master, 3)}
}

func (s *srtcpSender) appendProtected(out []byte, packet []byte) []byte {
	ssrc := binary.BigEndian.Uint32(packet[4:])
	start := len(out)
	out = append(out, packet...)
	s.keys.xorKeyStream(ssrc, uint64(s.index), out[start+8:])
	out = binary.BigEndian.AppendUint32(out, 0x80000000|s.index)
	out = append(out, s.keys.tag(out[start:])...)
	s.index = (s.index + 1) & 0x7fffffff
	return out
}
