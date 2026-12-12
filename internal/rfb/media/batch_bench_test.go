package media

import (
	"encoding/binary"
	"net"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/udpbatch"
)

type batchBenchmarkSink struct {
	Sink
	frames chan struct{}
}

func (s batchBenchmarkSink) VideoAccessUnit(VideoAccessUnit) { s.frames <- struct{}{} }
func (s batchBenchmarkSink) StreamStopped(error)             {}

func BenchmarkVideoUDPBatch(b *testing.B) {
	const count, size, ssrc = 64, 1200, 1
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		b.Fatal(err)
	}
	defer server.Close()
	conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		b.Fatal(err)
	}
	defer conn.Close()
	if err := conn.SetReadBuffer(videoReceiveBuffer); err != nil {
		b.Fatal(err)
	}
	reader, ok := udpbatch.New(conn, maxDatagram, readBatchSize)
	if !ok {
		b.Skip("requires a connected UDP batch reader")
	}
	master := [masterKeyLength]byte{1}
	keys := deriveSessionKeys(master[:], 0)
	sink := batchBenchmarkSink{frames: make(chan struct{}, 1)}
	s := NewStream(StreamConfig{Offer: &Offer{options: OfferOptions{TilesPerFrame: 1, ImmediatePlayout: true}}, Sink: sink})
	s.video = &leg{conn: conn, reader: reader, srtp: newSRTPReceiver(master[:]), sender: newSRTCPSender(master[:]), sources: make(map[uint32]*receptionStats)}
	s.wg.Add(1)
	go s.receiveVideo(s.video)
	defer s.Close()

	var packets [count][]byte
	for i := range packets {
		packets[i] = make([]byte, 12+size, 12+size+authTagLength)
	}
	local := conn.LocalAddr().(*net.UDPAddr).AddrPort()
	var index uint64
	var timestamp uint32
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	b.SetBytes(count * (12 + size + authTagLength))
	for b.Loop() {
		for i, packet := range packets {
			clear(packet)
			packet[0], packet[1], packet[12], packet[13], packet[14] = 0x80, payloadTypeHEVC, hevcNALFragment<<1, 1, 19
			if i == 0 {
				packet[14] |= 0x80
			}
			if i == count-1 {
				packet[1] |= 0x80
				packet[14] |= 0x40
			}
			binary.BigEndian.PutUint16(packet[2:], uint16(index))
			binary.BigEndian.PutUint32(packet[4:], timestamp)
			binary.BigEndian.PutUint32(packet[8:], ssrc)
			keys.xorKeyStream(ssrc, index, packet[12:])
			wire := append(packet, keys.rtpTag(packet, uint32(index>>16))...)
			if _, err := server.WriteToUDPAddrPort(wire, local); err != nil {
				b.Fatal(err)
			}
			index++
		}
		timestamp += 1500
		select {
		case <-sink.frames:
		case <-timer.C:
			b.Fatalf("missing frame: %+v", s.Stats())
		}
		timer.Reset(5 * time.Second)
	}
}
