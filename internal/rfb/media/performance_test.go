package media

import (
	"encoding/binary"
	"testing"
	"time"
)

func benchmarkRTP(sequence uint16, timestamp uint32, size int, marker bool) []byte {
	data := make([]byte, 12+size)
	data[0], data[1] = 0x80, 96
	if marker {
		data[1] |= 0x80
	}
	binary.BigEndian.PutUint16(data[2:], sequence)
	binary.BigEndian.PutUint32(data[4:], timestamp)
	binary.BigEndian.PutUint32(data[8:], 1)
	return data
}

func BenchmarkRTPParse(b *testing.B) {
	data := benchmarkRTP(1, 1, 1200, true)
	data[0] |= 0x31 // One CSRC, an extension header, and padding.
	binary.BigEndian.PutUint16(data[18:], 3)
	data[len(data)-1] = 4
	b.SetBytes(int64(len(data)))
	for b.Loop() {
		packet, err := parseRTPHeader(data)
		if err != nil {
			b.Fatal(err)
		}
		if _, err = parseRTPPayload(data, packet); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkSRTPUnprotect(b *testing.B) {
	const ssrc, payloadSize, batch = 1, 1200, 256
	master := [46]byte{1}
	keys := deriveSessionKeys(master[:], 0)
	receiver := newSRTPReceiver(master[:])
	var datagrams [batch][]byte
	for i := range datagrams {
		data := benchmarkRTP(uint16(i), uint32(i*3000), payloadSize, true)
		keys.xorKeyStream(ssrc, uint64(i), data[12:])
		datagrams[i] = append(data, keys.rtpTag(data, 0)...)
	}
	packet := make([]byte, len(datagrams[0]))
	i := 0
	b.SetBytes(int64(len(packet)))
	for b.Loop() {
		if i == batch {
			*receiver.replays[ssrc] = replayState{}
			i = 0
		}
		copy(packet, datagrams[i])
		if _, err := receiver.unprotect(packet); err != nil {
			b.Fatal(err)
		}
		i++
	}
}

func BenchmarkVideoDepacketize(b *testing.B) {
	const fragments, payloadSize = 48, 1200
	var packets [fragments][]byte
	for i := range packets {
		data := benchmarkRTP(uint16(i), 0, payloadSize, i == fragments-1)
		data[12], data[13], data[14] = hevcNALFragment<<1, 1, 1
		if i == 0 {
			data[14] |= 0x80
		}
		if i == fragments-1 {
			data[14] |= 0x40
		}
		packets[i] = data
	}
	for _, reordered := range []bool{false, true} {
		name := "InOrder"
		var order [fragments]int
		for i := range order {
			order[i] = i
		}
		if reordered {
			name = "Reordered"
			for i := 1; i+2 < fragments; i += 3 {
				order[i], order[i+2] = order[i+2], order[i]
			}
		}
		b.Run(name, func(b *testing.B) {
			var emitted accessUnit
			d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
				if damaged {
					b.Fatal("unexpected damaged frame")
				}
				emitted = unit
			})
			var sequence uint16
			var timestamp uint32
			b.SetBytes(fragments * payloadSize)
			for b.Loop() {
				for _, index := range order {
					data := packets[index]
					binary.BigEndian.PutUint16(data[2:], sequence+uint16(index))
					binary.BigEndian.PutUint32(data[4:], timestamp)
					packet, err := parseRTPHeader(data)
					if err != nil {
						b.Fatal(err)
					}
					packet, err = parseRTPPayload(data, packet)
					if err != nil {
						b.Fatal(err)
					}
					d.push(packet, int64(timestamp))
				}
				if emitted.timestamp != timestamp || len(emitted.data) != fragments*(payloadSize-3)+6 {
					b.Fatal("incomplete frame")
				}
				sequence += fragments
				timestamp += 3000
			}
		})
	}
}

func BenchmarkRTCPFeedback(b *testing.B) {
	now := time.Unix(1, 0)
	sources := make(map[uint32]*receptionStats)
	for ssrc := uint32(1); ssrc <= 16; ssrc++ {
		stats := &receptionStats{}
		stats.record(1, 3000, 90000, now)
		sources[ssrc] = stats
	}
	master := [46]byte{1}
	sender := newSRTCPSender(master[:])
	receiver := newSRTCPReceiver(master[:])
	report := make([]byte, 0, 256)
	datagram := make([]byte, 0, 256)
	b.SetBytes(8 + maxReportBlocks*24 + 4 + authTagLength)
	for b.Loop() {
		report = appendReceiverReport(report[:0], 17, sources, now)
		datagram = sender.appendProtected(datagram[:0], report)
		if _, err := receiver.unprotect(datagram); err != nil {
			b.Fatal(err)
		}
	}
}
