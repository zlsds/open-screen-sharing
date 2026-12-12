package media

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"math/rand/v2"
	"net"
	"net/netip"
	"runtime"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/udpbatch"
)

func TestReplayWindowAgainstIndexSet(t *testing.T) {
	random := rand.New(rand.NewPCG(19, 87))
	var replay replayState
	seen := make(map[uint64]bool)
	highest := uint64(65_520)
	check := func(index uint64) bool {
		want := index > highest || highest-index < replayWindowSize && !seen[index]
		got := replay.check(index)
		if got != want {
			t.Fatalf("check(%d) = %t, want %t (highest %d)", index, got, want, highest)
		}
		return got
	}
	seen[highest] = true
	replay.accept(highest)
	for step := range 3000 {
		var index uint64
		switch step % 7 {
		case 0:
			index = highest + 1
		case 1:
			index = highest + 2
		case 2:
			index = highest + 63
		case 3:
			index = highest + replayWindowSize - 1
		case 4:
			index = highest + replayWindowSize
		default:
			index = highest - uint64(random.IntN(replayWindowSize+1))
		}
		if check(index) {
			replay.accept(index)
			seen[index] = true
			highest = max(highest, index)
		}
		check(index)
		check(highest - replayWindowSize)
		check(highest - replayWindowSize + 1)
		for range 16 {
			check(highest - uint64(random.IntN(replayWindowSize+1)))
		}
	}
}

type videoLoopbackSink struct {
	Sink
	units   chan VideoAccessUnit
	stopped chan error
}

func (s videoLoopbackSink) VideoAccessUnit(unit VideoAccessUnit) {
	unit.Data = bytes.Clone(unit.Data)
	s.units <- unit
}

func (s videoLoopbackSink) StreamStopped(err error) {
	s.stopped <- err
}

func TestSRTPVideoLoopbackReorderAcrossRollover(t *testing.T) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "linux" {
		t.Skip("requires a platform with the connected UDP batch reader")
	}
	local := netip.MustParseAddr("127.0.0.1")
	socket, err := net.ListenUDP("udp4", net.UDPAddrFromAddrPort(netip.AddrPortFrom(local, 0)))
	if err != nil {
		t.Fatal(err)
	}
	defer socket.Close()
	sink := videoLoopbackSink{units: make(chan VideoAccessUnit, 4), stopped: make(chan error, 1)}
	offer := &Offer{
		options:      OfferOptions{TilesPerFrame: 1, ImmediatePlayout: true},
		videoSend:    [masterKeyLength]byte{3},
		videoReceive: [masterKeyLength]byte{9, 32: 7, 39: 12, 45: 19},
		videoSSRC:    5,
	}
	// The peers share a loopback address, so give them different local ports.
	conn, err := net.DialUDP("udp4", nil, socket.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	reader, created := udpbatch.New(conn, maxDatagram, readBatchSize)
	if !created {
		t.Fatal("could not create the UDP batch reader")
	}
	stream := NewStream(StreamConfig{Offer: offer, Remote: local, Local: local, Sink: sink})
	stream.video = &leg{
		conn:      conn,
		reader:    reader,
		localSSRC: offer.videoSSRC,
		srtp:      newSRTPReceiver(offer.videoReceive[:]),
		sender:    newSRTCPSender(offer.videoSend[:]),
		sources:   make(map[uint32]*receptionStats),
	}
	stream.wg.Add(1)
	go stream.receiveVideo(stream.video)
	defer stream.Close()
	destination := conn.LocalAddr().(*net.UDPAddr).AddrPort()

	const ssrc = 0x47192301
	keys := deriveSessionKeys(offer.videoReceive[:], 0)
	masterCipher, err := aes.NewCipher(offer.videoReceive[:32])
	if err != nil {
		t.Fatal(err)
	}
	var salt [aes.BlockSize]byte
	copy(salt[:], offer.videoReceive[32:])
	salt[7] ^= 2
	var derivedSalt [aes.BlockSize]byte
	cipher.NewCTR(masterCipher, salt[:]).XORKeyStream(derivedSalt[:sessionSaltLength], derivedSalt[:sessionSaltLength])

	protected := func(index uint64, flags, pictureByte byte) []byte {
		body := benchmarkRTP(uint16(index), 6200, 4, flags&0x40 != 0)
		body[1] = body[1]&0x80 | payloadTypeHEVC
		binary.BigEndian.PutUint32(body[8:], ssrc)
		copy(body[12:], []byte{hevcNALFragment << 1, 1, flags | 19, pictureByte})
		if flags&0x40 != 0 {
			body[0] |= 0x20
			body = append(body, 0, 2)
		}
		iv := derivedSalt
		var counter [aes.BlockSize]byte
		binary.BigEndian.PutUint32(counter[4:8], ssrc)
		binary.BigEndian.PutUint64(counter[8:], index<<16)
		for i := range iv {
			iv[i] ^= counter[i]
		}
		cipher.NewCTR(keys.block, iv[:]).XORKeyStream(body[12:], body[12:])
		return append(body, keys.rtpTag(body, uint32(index>>16))...)
	}

	start := protected(65534, 0x80, 0x11)
	middle := protected(65535, 0, 0x22)
	end := protected(65536, 0x40, 0x32)
	forged := bytes.Clone(middle)
	forged[len(forged)-1] ^= 0x80
	for _, packet := range [][]byte{start, end, end, forged, middle} {
		if _, err := socket.WriteToUDPAddrPort(packet, destination); err != nil {
			t.Fatal(err)
		}
	}

	select {
	case unit := <-sink.units:
		want := []byte{0, 0, 0, 5, 19 << 1, 1, 0x11, 0x22, 0x32}
		if !unit.Sync || !unit.FrameEnd || unit.Timestamp != 6200 || !bytes.Equal(unit.Data, want) {
			t.Fatalf("unexpected unit: %+v, want data %x", unit, want)
		}
		stats := stream.Stats()
		if stats.VideoPackets != 3 || stats.AuthFailures != 1 || stats.VideoLosses != 0 {
			t.Fatalf("unexpected stream stats: %+v", stats)
		}
	case err := <-sink.stopped:
		t.Fatalf("loopback stream stopped early: %v", err)
	case <-time.After(time.Second):
		t.Fatalf("loopback stream delivered no frame: %+v", stream.Stats())
	}
}
