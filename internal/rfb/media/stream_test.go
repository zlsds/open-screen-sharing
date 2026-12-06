package media

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/udpbatch"
)

type streamTestSink struct {
	Sink
	stopped chan error
}

func (s streamTestSink) StreamStopped(err error) {
	s.stopped <- err
}

func TestStreamSilenceRecoveryAndStop(t *testing.T) {
	t.Run("heartbeat keeps idle display alive", func(t *testing.T) {
		now := time.Unix(100, 0)
		stream := NewStream(StreamConfig{Restart: func() bool {
			t.Error("restarted an active heartbeat")
			return true
		}})
		key := make([]byte, 32+sessionSaltLength)
		video := &leg{reports: newSRTCPReceiver(key), heard: true, lastHeardAt: now}
		sender := newSRTCPSender(key)
		sr := make([]byte, 28)
		copy(sr, []byte{0x80, rtcpSenderReport, 0, 6, 0, 0, 0, 1})

		now = now.Add(2 * senderReportSilenceLimit)
		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("restarted before observing a video Sender Report")
		}
		if !stream.handleReports(video, sender.appendProtected(nil, sr), now) || !video.heardSenderReport {
			t.Fatal("video Sender Report was not recorded")
		}
		if stream.checkVideoSilence(video, nil, now.Add(senderReportSilenceLimit)) || stream.restarts != 0 {
			t.Fatal("restarted within heartbeat timeout")
		}
		if got := stream.Stats().SenderReports; got != 1 {
			t.Fatalf("SenderReports = %d, want 1", got)
		}
	})

	t.Run("unanswered FIR restarts without Sender Reports", func(t *testing.T) {
		now := time.Unix(100, 0)
		restarts := 0
		stream := NewStream(StreamConfig{Restart: func() bool {
			restarts++
			return true
		}})
		video := &leg{heard: true, lastHeardAt: now.Add(-2 * restartLimit)}
		assembler := &videoAssembler{awaitingSync: true}
		stream.firstKeyframeRequest = now

		if stream.checkVideoSilence(video, assembler, now.Add(restartLimit+time.Millisecond)) || restarts != 1 {
			t.Fatalf("expected one restart after FIR timeout, got %d", restarts)
		}
	})

	t.Run("stops with ErrStreamSilent after restart budget is exhausted", func(t *testing.T) {
		sink := streamTestSink{stopped: make(chan error, 1)}
		restarts := 0
		stream := NewStream(StreamConfig{Sink: sink, Restart: func() bool {
			restarts++
			return true
		}})
		now := time.Unix(100, 0)
		video := &leg{heard: true, heardSenderReport: true, lastHeardAt: now.Add(-time.Minute)}

		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stopped on first restart attempt")
		}
		for range restartAttempts - 1 {
			stream.answeredAt = now
			now = now.Add(restartLimit + time.Millisecond)
			if stream.checkVideoSilence(video, nil, now) {
				t.Fatal("stopped before exhausting restart budget")
			}
		}
		stream.answeredAt = now
		if !stream.checkVideoSilence(video, nil, now.Add(restartLimit+time.Millisecond)) {
			t.Fatal("stream did not stop after exhausting restart budget")
		}
		if restarts != restartAttempts {
			t.Fatalf("restarts = %d, want %d", restarts, restartAttempts)
		}
		if err := <-sink.stopped; !errors.Is(err, ErrStreamSilent) {
			t.Fatalf("StreamStopped error = %v, want %v", err, ErrStreamSilent)
		}
	})
}

func TestVideoAssemblerReorderFloors(t *testing.T) {
	since := int64(time.Second)

	fourBand := newVideoAssembler(CodecHEVC, 4, true, nil, nil, func() {
		t.Error("unexpected loss callback during 4-band AWDL delay window")
	})
	fourBandDeadline := fourBand.giveUpAt(2400, since, true)
	if wait := time.Duration(fourBandDeadline - since); wait < 80*time.Millisecond || wait != minReorderWait {
		t.Fatalf("4-band newer reorder wait = %v, want %v (>= 80ms AWDL retry tolerance)", wait, minReorderWait)
	}
	if fourBand.losses != 0 || fourBand.wantsKeyframe() {
		t.Fatalf("4-band triggered loss/keyframe unexpectedly: losses=%d wantsKeyframe=%v", fourBand.losses, fourBand.wantsKeyframe())
	}

	singleBand := newVideoAssembler(CodecHEVC, 1, true, nil, nil, nil)
	singleBandDeadline := singleBand.giveUpAt(2400, since, true)
	if wait := time.Duration(singleBandDeadline - since); wait != newerSingleBandReorderWait {
		t.Fatalf("1-band newer reorder wait = %v, want %v", wait, newerSingleBandReorderWait)
	}
}

func TestVideoAssemblerAdaptiveSingleBandReorderFloor(t *testing.T) {
	since := int64(time.Second)

	t.Run("stretches single-band floor with OWRD and caps at max", func(t *testing.T) {
		var owrd time.Duration
		assembler := newVideoAssembler(CodecHEVC, 1, true, nil, nil, nil)
		assembler.owrdDelay = func() time.Duration { return owrd }

		tests := []struct {
			owrd time.Duration
			want time.Duration
		}{
			{0, newerSingleBandReorderWait},
			{-10 * time.Millisecond, newerSingleBandReorderWait},
			{40 * time.Millisecond, 115 * time.Millisecond},
			{60 * time.Millisecond, 145 * time.Millisecond},
			{100 * time.Millisecond, maxAdaptiveSingleBandReorderWait},
			{500 * time.Millisecond, maxAdaptiveSingleBandReorderWait},
		}
		for _, tc := range tests {
			owrd = tc.owrd
			deadline := assembler.giveUpAt(2400, since, true)
			if got := time.Duration(deadline - since); got != tc.want {
				t.Errorf("owrd=%v: giveUpAt wait = %v, want %v", tc.owrd, got, tc.want)
			}
		}
	})

	t.Run("4-band assembler keeps fixed minReorderWait regardless of OWRD", func(t *testing.T) {
		assembler := newVideoAssembler(CodecHEVC, 4, true, nil, nil, nil)
		assembler.owrdDelay = func() time.Duration { return 60 * time.Millisecond }
		deadline := assembler.giveUpAt(2400, since, true)
		if got := time.Duration(deadline - since); got != minReorderWait {
			t.Fatalf("4-band giveUpAt wait = %v, want %v", got, minReorderWait)
		}
	})

	t.Run("startVideoAssembler wires atomic OWRD callback", func(t *testing.T) {
		offer := &Offer{}
		offer.options.TilesPerFrame = 1
		offer.options.ImmediatePlayout = true
		s := NewStream(StreamConfig{Offer: offer})
		video := &leg{}
		assembler, err := s.startVideoAssembler(video, rtpPacket{payloadType: payloadTypeHEVC}, nil)
		if err != nil || assembler == nil {
			t.Fatalf("startVideoAssembler = (%v, %v), want non-nil assembler", assembler, err)
		}
		if got := time.Duration(assembler.giveUpAt(2400, since, true) - since); got != newerSingleBandReorderWait {
			t.Fatalf("initial wait = %v, want %v", got, newerSingleBandReorderWait)
		}
		s.owrd.Store(int64(40 * time.Millisecond))
		if got := time.Duration(assembler.giveUpAt(2400, since, true) - since); got != 115*time.Millisecond {
			t.Fatalf("wait with 40ms OWRD = %v, want 115ms", got)
		}
	})
}

func TestIsTransientUDPError(t *testing.T) {
	transient := []error{
		syscall.ENOBUFS,
		syscall.EHOSTUNREACH,
		syscall.ENETUNREACH,
		syscall.ENETDOWN,
		syscall.EHOSTDOWN,
		syscall.ECONNRESET,
		syscall.EINTR,
		fmt.Errorf("wrapped: %w", syscall.EHOSTUNREACH),
	}
	for _, err := range transient {
		if !isTransientUDPError(err) {
			t.Errorf("isTransientUDPError(%v) = false, want true", err)
		}
	}
	nonTransient := []error{
		nil,
		syscall.ECONNREFUSED,
		syscall.EBADF,
		syscall.EINVAL,
	}
	for _, err := range nonTransient {
		if isTransientUDPError(err) {
			t.Errorf("isTransientUDPError(%v) = true, want false", err)
		}
	}
}

type poolCheckSink struct {
	Sink
	count    int
	lastData []byte
}

func (s *poolCheckSink) VideoAccessUnit(unit VideoAccessUnit) {
	s.count++
	s.lastData = append(s.lastData[:0], unit.Data...)
}

func TestVideoAssemblerUnitBufferPool(t *testing.T) {
	sink := &poolCheckSink{}
	assembler := newVideoAssembler(CodecHEVC, 1, true, sink, &senderClock{}, func() {})
	var seq uint16
	for frame := range 100 {
		ts := uint32(frame * 400)
		payload := []byte{19 << 1, 1, byte(frame), 0x02}
		assembler.push(rtpPacket{
			marker:      true,
			payloadType: payloadTypeHEVC,
			sequence:    seq,
			timestamp:   ts,
			ssrc:        1,
			payload:     payload,
		}, int64(frame+1)*int64(time.Millisecond))
		seq++
		want := []byte{0, 0, 0, 4, 19 << 1, 1, byte(frame), 0x02}
		if !bytes.Equal(sink.lastData, want) {
			t.Fatalf("frame %d data = %x, want %x", frame, sink.lastData, want)
		}
	}
	if sink.count != 100 {
		t.Fatalf("delivered = %d, want 100", sink.count)
	}
	if len(assembler.unitPool) == 0 || len(assembler.unitPool) > maxPooledUnitBuffers {
		t.Fatalf("unitPool len = %d, want 1..%d", len(assembler.unitPool), maxPooledUnitBuffers)
	}
}

func TestVideoAssemblerUnitPoolBestFitPreservesSmallBuffers(t *testing.T) {
	assembler := newVideoAssembler(CodecHEVC, 4, true, &poolCheckSink{}, &senderClock{}, func() {})
	assembler.recycleUnitBuffer(make([]byte, 0, 4096))
	assembler.recycleUnitBuffer(make([]byte, 0, 65536))
	assembler.recycleUnitBuffer(make([]byte, 0, 16384))

	// Requesting a 45 KB buffer must pick 65536 without discarding 4096 or 16384.
	large := assembler.takeUnitBuffer(45000)
	if cap(large) != 65536 {
		t.Fatalf("large cap = %d, want 65536", cap(large))
	}
	if len(assembler.unitPool) != 2 {
		t.Fatalf("unitPool len after taking large = %d, want 2 preserved smaller buffers", len(assembler.unitPool))
	}

	// Requesting a 4 KB buffer must pick 4096 (best fit), leaving 16384 intact.
	small := assembler.takeUnitBuffer(4000)
	if cap(small) != 4096 {
		t.Fatalf("small cap = %d, want 4096", cap(small))
	}
	mid := assembler.takeUnitBuffer(12000)
	if cap(mid) != 16384 {
		t.Fatalf("mid cap = %d, want 16384", cap(mid))
	}

	// Requesting a buffer larger than everything in pool must NOT discard smaller pooled buffers.
	assembler.recycleUnitBuffer(small)
	huge := assembler.takeUnitBuffer(100000)
	if cap(huge) < 100000 {
		t.Fatalf("huge cap = %d, want >= 100000", cap(huge))
	}
	if len(assembler.unitPool) != 1 || cap(assembler.unitPool[0]) != 4096 {
		t.Fatalf("smaller buffer was discarded on miss: pool len=%d", len(assembler.unitPool))
	}
}

func TestDepacketizerGapTimerPreservesEarliestArrivalAcrossSecondGap(t *testing.T) {
	var emitted []accessUnit
	d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
		emitted = append(emitted, unit)
	})
	pkt := func(seq uint16, ts uint32, marker bool) rtpPacket {
		return rtpPacket{
			marker:      marker,
			payloadType: payloadTypeHEVC,
			sequence:    seq,
			timestamp:   ts,
			ssrc:        1,
			payload:     []byte{19 << 1, 1, byte(seq), 0x02},
		}
	}
	ms := func(v int64) int64 { return v * int64(time.Millisecond) }

	// Seq 10 delivered cleanly -> nextSequence = 11.
	d.push(pkt(10, 1000, true), ms(0))
	// Seq 11 missing; seq 12 arrives at 1ms -> gapSince = 1ms.
	d.push(pkt(12, 1400, true), ms(1))
	// Seq 13 also missing; seq 14 arrives at 2ms (held with arrival = 2ms).
	d.push(pkt(14, 1800, true), ms(2))

	// At 111ms, first gap (seq 11) expires: skipGap drains seq 12 and stops at missing seq 13.
	// gapSince MUST reflect seq 14's arrival (2ms), NOT reset to 111ms!
	d.giveUp(ms(111))
	_, since, _, stalled := d.stalled()
	if !stalled {
		t.Fatal("expected depacketizer to remain stalled on second gap (seq 13)")
	}
	if since != ms(2) {
		t.Fatalf("second gap since = %v, want %v (earliest remaining held arrival, not 111ms)", time.Duration(since), 2*time.Millisecond)
	}
	if len(emitted) != 2 {
		t.Fatalf("emitted = %d, want 2 (seq 10 and seq 12)", len(emitted))
	}
}

func TestDepacketizerReusesUnchangedParameterSetsWithoutCloning(t *testing.T) {
	known := [][]byte{
		{hevcNALVPS << 1, 1, 0xaa},
		{hevcNALSPS << 1, 1, 0xbb},
		{hevcNALPPS << 1, 1, 0xcc},
	}
	var lastUnit accessUnit
	d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
		if damaged {
			t.Fatal("unexpected damaged unit")
		}
		lastUnit = unit
	})
	d.knownParameterSets = func() [][]byte { return known }

	// Build an HEVC AP (aggregation packet, NAL type 48) with VPS + SPS + PPS + IDR.
	var ap []byte
	ap = append(ap, hevcNALAggregation<<1, 1)
	appendItem := func(nal []byte) {
		ap = binary.BigEndian.AppendUint16(ap, uint16(len(nal)))
		ap = append(ap, nal...)
	}
	for _, ps := range known {
		appendItem(ps)
	}
	appendItem([]byte{19 << 1, 1, 0xdd, 0x02})

	d.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 1, timestamp: 1000, ssrc: 1, payload: ap}, int64(time.Millisecond))
	if len(lastUnit.parameterSets) != len(known) {
		t.Fatalf("parameterSets len = %d, want %d", len(lastUnit.parameterSets), len(known))
	}
	// Identical parameter sets must reuse the existing backing slice directly without cloning.
	if &lastUnit.parameterSets[0] != &known[0] {
		t.Fatal("unchanged parameter sets were needlessly cloned")
	}

	// Mutating one byte in PPS must allocate fresh parameter sets.
	changedAP := bytes.Clone(ap)
	changedAP[len(changedAP)-8] ^= 0xff
	d.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 2, timestamp: 1400, ssrc: 1, payload: changedAP}, 2*int64(time.Millisecond))
	if &lastUnit.parameterSets[0] == &known[0] {
		t.Fatal("changed parameter sets incorrectly reused stale slice")
	}
}

func TestStreamAsyncCoalescedLTRAcknowledgment(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	key := make([]byte, masterKeyLength)
	key[0] = 41
	receiver := newSRTCPReceiver(key)

	s := NewStream(StreamConfig{Sink: streamTestSink{stopped: make(chan error, 1)}})
	s.video = &leg{
		conn:      conn,
		localSSRC: 0x11223344,
		sender:    newSRTCPSender(key),
		sources:   make(map[uint32]*receptionStats),
		heard:     true,
	}

	// Queue multiple LTR-ACKs before feedback() starts to verify coalescing to the latest order.
	assembler := &videoAssembler{}
	assembler.acknowledgment, assembler.acknowledgmentPending = 10, true
	s.queueVideoAcknowledgment(s.video, assembler)
	assembler.acknowledgment, assembler.acknowledgmentPending = 42, true
	s.queueVideoAcknowledgment(s.video, assembler)

	s.wg.Add(1)
	go s.feedback()
	defer s.Close()

	buf := make([]byte, 2048)
	deadline := time.Now().Add(time.Second)
	var gotOrder uint32
	found := false
	for !found {
		if err := server.SetReadDeadline(deadline); err != nil {
			t.Fatal(err)
		}
		n, _, err := server.ReadFromUDP(buf)
		if err != nil {
			t.Fatalf("did not receive async LTR-ACK: %v", err)
		}
		plain, err := receiver.unprotect(buf[:n])
		if err != nil {
			t.Fatalf("SRTCP unprotect failed: %v", err)
		}
		if len(plain) == 16 && plain[1] == rtcpApplication && binary.BigEndian.Uint32(plain[8:12]) == 5 {
			gotOrder = binary.BigEndian.Uint32(plain[12:16])
			found = true
		}
	}
	if gotOrder != 42 {
		t.Fatalf("coalesced LTR-ACK order = %d, want 42", gotOrder)
	}
}

type audioCheckSink struct {
	Sink
	packets [][]byte
	lost    []int
}

func (s *audioCheckSink) AudioFormat(AudioFormat) {}
func (s *audioCheckSink) AudioPacket(packet AudioPacket) {
	s.packets = append(s.packets, bytes.Clone(packet.Data))
	s.lost = append(s.lost, packet.Lost)
}

func TestAudioReceiverInOrderAndReordered(t *testing.T) {
	sink := &audioCheckSink{}
	receiver := &audioReceiver{sink: sink}
	now := time.Unix(10, 0)
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 1, timestamp: 480, ssrc: 7, payload: []byte("a1")}, now)
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 3, timestamp: 1440, ssrc: 7, payload: []byte("a3")}, now)
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 2, timestamp: 960, ssrc: 7, payload: []byte("a2")}, now)
	if len(sink.packets) != 3 {
		t.Fatalf("packets = %d, want 3", len(sink.packets))
	}
	for i, want := range []string{"a1", "a2", "a3"} {
		if string(sink.packets[i]) != want || sink.lost[i] != 0 {
			t.Fatalf("packet[%d] = (%q, lost=%d), want (%q, 0)", i, sink.packets[i], sink.lost[i], want)
		}
	}
	if len(receiver.spare) != 1 {
		t.Fatalf("spare len = %d, want 1 recycled buffer", len(receiver.spare))
	}
	if !receiver.nextDeadline().IsZero() {
		t.Fatalf("nextDeadline when empty = %v, want zero", receiver.nextDeadline())
	}
}

func TestAudioReorderWaitCellularTolerance(t *testing.T) {
	if audioReorderWait != 45*time.Millisecond {
		t.Fatalf("audioReorderWait = %v, want 45ms", audioReorderWait)
	}
	sink := &audioCheckSink{}
	receiver := &audioReceiver{sink: sink}
	t0 := time.Unix(10, 0)
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 1, timestamp: 480, ssrc: 7, payload: []byte("a1")}, t0)
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 3, timestamp: 1440, ssrc: 7, payload: []byte("a3")}, t0)
	// Delayed packet arriving at 35ms (typical cellular HARQ jitter) must not be skipped.
	receiver.tick(t0.Add(35 * time.Millisecond))
	if len(sink.packets) != 1 {
		t.Fatalf("prematurely skipped at 35ms: delivered %d packets, want 1", len(sink.packets))
	}
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 2, timestamp: 960, ssrc: 7, payload: []byte("a2")}, t0.Add(35*time.Millisecond))
	if len(sink.packets) != 3 || sink.lost[1] != 0 || sink.lost[2] != 0 {
		t.Fatalf("reordered packet within 45ms grace failed: packets=%d lost=%v", len(sink.packets), sink.lost)
	}
	// Missing packet still absent at 45ms is skipped cleanly.
	receiver.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 5, timestamp: 2400, ssrc: 7, payload: []byte("a5")}, t0.Add(40*time.Millisecond))
	receiver.tick(t0.Add(40*time.Millisecond + audioReorderWait))
	if len(sink.packets) != 4 || sink.lost[3] != 1 {
		t.Fatalf("expected skip after 45ms wait: packets=%d lost=%v", len(sink.packets), sink.lost)
	}
}

type asyncAudioSink struct {
	Sink
	packets chan AudioPacket
}

func (s asyncAudioSink) AudioFormat(AudioFormat)        {}
func (s asyncAudioSink) AudioPacket(packet AudioPacket) { s.packets <- packet }
func (s asyncAudioSink) StreamStopped(error)            {}

func TestReceiveAudioZeroPollReorderAndClose(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	reader, ok := udpbatch.New(conn, maxDatagram, audioBatchSize)
	if !ok {
		t.Skip("requires batched UDP reader")
	}

	master := [masterKeyLength]byte{7}
	keys := deriveSessionKeys(master[:], 0)
	sink := asyncAudioSink{packets: make(chan AudioPacket, 8)}
	s := NewStream(StreamConfig{Offer: &Offer{}, Sink: sink})
	s.audio = &leg{
		conn:    conn,
		reader:  reader,
		srtp:    newSRTPReceiver(master[:]),
		reports: newSRTCPReceiver(master[:]),
		sender:  newSRTCPSender(master[:]),
		sources: make(map[uint32]*receptionStats),
	}
	s.wg.Add(1)
	go s.receiveAudio(s.audio)

	local := conn.LocalAddr().(*net.UDPAddr).AddrPort()
	sendAudio := func(seq uint16, ts uint32, body string) {
		pkt := make([]byte, 12+len(body), 12+len(body)+authTagLength)
		pkt[0], pkt[1] = 0x80, payloadTypeAudio
		binary.BigEndian.PutUint16(pkt[2:], seq)
		binary.BigEndian.PutUint32(pkt[4:], ts)
		binary.BigEndian.PutUint32(pkt[8:], 99)
		copy(pkt[12:], body)
		keys.xorKeyStream(99, uint64(seq), pkt[12:])
		wire := append(pkt, keys.rtpTag(pkt, 0)...)
		if _, err := server.WriteToUDPAddrPort(wire, local); err != nil {
			t.Fatal(err)
		}
	}

	sendAudio(1, 480, "one")
	select {
	case got := <-sink.packets:
		if string(got.Data) != "one" || got.Lost != 0 {
			t.Fatalf("first audio = (%q, lost=%d), want (one, 0)", got.Data, got.Lost)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for in-order audio packet")
	}

	// Skip seq 2 and send seq 3: receiveAudio must arm audioReorderWait and skip seq 2.
	sendAudio(3, 1440, "three")
	select {
	case got := <-sink.packets:
		if string(got.Data) != "three" || got.Lost != 1 {
			t.Fatalf("skipped audio = (%q, lost=%d), want (three, 1)", got.Data, got.Lost)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for audioReorderWait skip")
	}

	// Close must unblock receiveAudio immediately even when idle with no read deadline.
	closed := make(chan struct{})
	go func() {
		_ = s.Close()
		close(closed)
	}()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("Close() did not unblock idle receiveAudio promptly")
	}
}

func TestVideoAssemblerFourBandInOrderAndFramePeriodRing(t *testing.T) {
	sink := &poolCheckSink{}
	assembler := newVideoAssembler(CodecHEVC, 4, true, sink, &senderClock{}, func() {
		t.Error("unexpected loss in 4-band in-order/reordered test")
	})
	assembler.expectAnswer(&Answer{SSRC: 100, Width: 1920, Height: 1080})

	makeBandPacket := func(band uint32, seq uint16, ts uint32, order uint16, sync bool, frameEnd bool) rtpPacket {
		nalType := byte(1)
		if sync {
			nalType = 19
		}
		ctrl := byte(0)
		if frameEnd {
			ctrl = 0x02
		}
		payload := []byte{nalType << 1, 1, byte(order >> 8), byte(order), ctrl}
		return rtpPacket{
			marker:      true,
			payloadType: payloadTypeHEVC,
			sequence:    seq,
			timestamp:   ts,
			ssrc:        100 + band,
			payload:     payload,
		}
	}

	var order uint16 = 1
	// Push 160 frames (> frameStepWindow=120) with alternating 400 and 800 tick steps.
	for frame := range 160 {
		ts := uint32(frame * 400)
		if frame > 130 {
			// Later frames use step 800 so old 400-tick entries roll out of the 120-frame ring.
			ts = uint32(130*400 + (frame-130)*800)
		}
		now := int64(frame+1) * int64(time.Millisecond)
		// Frame 5 tests out-of-order band arrival (band 1 before band 0).
		if frame == 5 {
			assembler.push(makeBandPacket(1, uint16(frame), ts, order+1, false, false), now)
			assembler.push(makeBandPacket(0, uint16(frame), ts, order, false, false), now)
			assembler.push(makeBandPacket(2, uint16(frame), ts, order+2, false, false), now)
			assembler.push(makeBandPacket(3, uint16(frame), ts, order+3, false, true), now)
			order += 4
			continue
		}
		for band := uint32(0); band < 4; band++ {
			assembler.push(makeBandPacket(band, uint16(frame), ts, order, frame == 0 && band == 0, band == 3), now)
			order++
		}
	}
	if sink.count != 160*4 {
		t.Fatalf("delivered units = %d, want %d", sink.count, 160*4)
	}
	if assembler.playoutDelay != 0 {
		t.Fatalf("immediate playoutDelay = %v, want 0", time.Duration(assembler.playoutDelay))
	}
	if assembler.framePeriod != 400 {
		t.Fatalf("framePeriod = %d, want 400 while 400-tick samples remain in 120-frame window", assembler.framePeriod)
	}
	// Push 100 more 800-tick frames so all 400-tick samples expire from the 120-frame ring.
	for frame := 160; frame < 260; frame++ {
		ts := uint32(130*400 + (frame-130)*800)
		now := int64(frame+1) * int64(time.Millisecond)
		for band := uint32(0); band < 4; band++ {
			assembler.push(makeBandPacket(band, uint16(frame), ts, order, false, band == 3), now)
			order++
		}
	}
	if assembler.framePeriod != 800 {
		t.Fatalf("framePeriod after ring rollover = %d, want 800", assembler.framePeriod)
	}
}

func TestReportScheduleRapidStartupPunch(t *testing.T) {
	t.Run("unheard sends 3 rapid startup punches then 1s interval", func(t *testing.T) {
		t0 := time.Unix(100, 0)
		schedule := newReportSchedule(t0) // punch #1 sent at 0ms

		type step struct {
			offset time.Duration
			want   bool
		}
		steps := []step{
			{50 * time.Millisecond, false},
			{100 * time.Millisecond, true}, // punch #2
			{150 * time.Millisecond, false},
			{200 * time.Millisecond, false},
			{250 * time.Millisecond, true}, // punch #3
			{300 * time.Millisecond, false},
			{500 * time.Millisecond, false},
			{1200 * time.Millisecond, false},
			{1250 * time.Millisecond, true}, // normal 1s interval after punch #3
		}
		for _, tc := range steps {
			if got := schedule.shouldSend(t0.Add(tc.offset), false); got != tc.want {
				t.Fatalf("shouldSend(+%v, heard=false) = %v, want %v", tc.offset, got, tc.want)
			}
		}
	})

	t.Run("stops rapid punches immediately when heard", func(t *testing.T) {
		t0 := time.Unix(100, 0)
		schedule := newReportSchedule(t0)

		for _, offset := range []time.Duration{
			50 * time.Millisecond,
			100 * time.Millisecond,
			250 * time.Millisecond,
			950 * time.Millisecond,
		} {
			if schedule.shouldSend(t0.Add(offset), true) {
				t.Fatalf("shouldSend(+%v, heard=true) = true, want false", offset)
			}
		}
		if !schedule.shouldSend(t0.Add(reportInterval), true) {
			t.Fatalf("shouldSend(+%v, heard=true) = false, want true", reportInterval)
		}
	})

	t.Run("stops remaining punch after heard mid-startup", func(t *testing.T) {
		t0 := time.Unix(100, 0)
		schedule := newReportSchedule(t0)

		if !schedule.shouldSend(t0.Add(100*time.Millisecond), false) {
			t.Fatal("expected punch #2 at +100ms while unheard")
		}
		if schedule.shouldSend(t0.Add(150*time.Millisecond), true) {
			t.Fatal("unexpected report at +150ms once heard")
		}
		if schedule.shouldSend(t0.Add(250*time.Millisecond), true) {
			t.Fatal("punch #3 was not suppressed after video became heard")
		}
		if !schedule.shouldSend(t0.Add(1100*time.Millisecond), true) {
			t.Fatal("expected normal 1s report at +1100ms (1s after punch #2)")
		}
	})

	t.Run("feedback sends 3 rapid SRTCP RRs while unheard and stops when heard", func(t *testing.T) {
		runCase := func(heard bool) int {
			server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}
			defer server.Close()
			conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()

			key := make([]byte, masterKeyLength)
			key[0] = 11
			receiver := newSRTCPReceiver(key)

			s := NewStream(StreamConfig{Sink: streamTestSink{stopped: make(chan error, 1)}})
			s.video = &leg{
				conn:      conn,
				localSSRC: 0x12345678,
				sender:    newSRTCPSender(key),
				sources:   make(map[uint32]*receptionStats),
				heard:     heard,
			}
			s.wg.Add(1)
			go s.feedback()
			defer s.Close()

			buf := make([]byte, 2048)
			deadline := time.Now().Add(450 * time.Millisecond)
			count := 0
			for {
				if err := server.SetReadDeadline(deadline); err != nil {
					t.Fatal(err)
				}
				n, _, err := server.ReadFromUDP(buf)
				if err != nil {
					if ne, ok := err.(net.Error); ok && ne.Timeout() {
						break
					}
					t.Fatal(err)
				}
				plain, err := receiver.unprotect(buf[:n])
				if err != nil {
					t.Fatalf("SRTCP unprotect failed: %v", err)
				}
				if len(plain) < 8 || plain[1] != rtcpReceiverReport {
					t.Fatalf("unexpected RTCP packet type %d (len=%d)", plain[1], len(plain))
				}
				count++
			}
			return count
		}

		if got := runCase(false); got != 3 {
			t.Fatalf("unheard rapid startup RR count in 450ms = %d, want 3", got)
		}
		if got := runCase(true); got != 1 {
			t.Fatalf("heard startup RR count in 450ms = %d, want 1", got)
		}
	})
}

func TestEffectiveKeyframeIntervalAndFIRThrottling(t *testing.T) {
	t.Run("clamps RTT-scaled interval to 250ms..1000ms", func(t *testing.T) {
		tests := []struct {
			rtt  time.Duration
			owrd time.Duration
			want time.Duration
		}{
			{0, 0, 250 * time.Millisecond},
			{-50 * time.Millisecond, 0, 250 * time.Millisecond},
			{500 * time.Microsecond, 0, 250 * time.Millisecond},
			{100 * time.Millisecond, 0, 250 * time.Millisecond},
			{200 * time.Millisecond, 0, 300 * time.Millisecond},
			{500 * time.Millisecond, 0, 750 * time.Millisecond},
			{800 * time.Millisecond, 0, time.Second},
			{2 * time.Second, 0, time.Second},
			// OWRD 2x floor protects against Surge-local / stale tiny TCP RTT.
			{0, 200 * time.Millisecond, 600 * time.Millisecond},
			{4 * time.Millisecond, 200 * time.Millisecond, 600 * time.Millisecond},
			{4 * time.Millisecond, 250 * time.Millisecond, 750 * time.Millisecond},
			{2 * time.Millisecond, 400 * time.Millisecond, time.Second},
			{500 * time.Millisecond, 10 * time.Millisecond, 750 * time.Millisecond},
		}
		for _, tc := range tests {
			if got := effectiveKeyframeInterval(tc.rtt, tc.owrd); got != tc.want {
				t.Errorf("effectiveKeyframeInterval(%v, %v) = %v, want %v", tc.rtt, tc.owrd, got, tc.want)
			}
		}
	})

	t.Run("requestKeyframeAt honors 2*owrd floor when TCP RTT is tiny", func(t *testing.T) {
		server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer server.Close()
		conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()

		key := make([]byte, masterKeyLength)
		key[0] = 29
		s := NewStream(StreamConfig{})
		s.SetRoundTrip(3 * time.Millisecond)        // Surge-local fake TCP SRTT
		s.owrd.Store(int64(200 * time.Millisecond)) // 2*owrd = 400ms => 600ms interval
		video := &leg{
			conn:      conn,
			localSSRC: 0x44445555,
			sender:    newSRTCPSender(key),
			sources:   make(map[uint32]*receptionStats),
		}

		t0 := time.Unix(300, 0)
		if !s.requestKeyframeAt(video, t0) {
			t.Fatal("first FIR was not sent")
		}
		if s.requestKeyframeAt(video, t0.Add(300*time.Millisecond)) {
			t.Fatal("FIR at +300ms bypassed 2*owrd-backed 600ms interval")
		}
		if s.requestKeyframeAt(video, t0.Add(599*time.Millisecond)) {
			t.Fatal("FIR at +599ms bypassed 2*owrd-backed 600ms interval")
		}
		if !s.requestKeyframeAt(video, t0.Add(600*time.Millisecond)) {
			t.Fatal("FIR at +600ms was unexpectedly throttled")
		}
	})

	t.Run("throttles repeated decoder FIRs within RTT-scaled interval and sends immediately when stale", func(t *testing.T) {
		server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer server.Close()
		conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()

		key := make([]byte, masterKeyLength)
		key[0] = 23
		receiver := newSRTCPReceiver(key)

		s := NewStream(StreamConfig{})
		s.SetRoundTrip(500 * time.Millisecond) // effective interval = 750ms
		video := &leg{
			conn:      conn,
			localSSRC: 0x22223333,
			sender:    newSRTCPSender(key),
			sources:   make(map[uint32]*receptionStats),
		}

		t0 := time.Unix(200, 0)
		if !s.requestKeyframeAt(video, t0) {
			t.Fatal("first FIR was not sent immediately")
		}
		if s.requestKeyframeAt(video, t0.Add(350*time.Millisecond)) {
			t.Fatal("decoder retry at +350ms bypassed 750ms RTT-scaled interval")
		}
		if s.requestKeyframeAt(video, t0.Add(749*time.Millisecond)) {
			t.Fatal("FIR at +749ms bypassed 750ms RTT-scaled interval")
		}
		if !s.requestKeyframeAt(video, t0.Add(750*time.Millisecond)) {
			t.Fatal("FIR at +750ms was unexpectedly throttled")
		}
		if !s.requestKeyframeAt(video, t0.Add(5*time.Second)) {
			t.Fatal("stale FIR at +5s was unexpectedly throttled")
		}

		if got := s.Stats().KeyframeRequests; got != 3 {
			t.Fatalf("KeyframeRequests = %d, want 3", got)
		}
		buf := make([]byte, 2048)
		for i := range 3 {
			if err := server.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
				t.Fatal(err)
			}
			n, _, err := server.ReadFromUDP(buf)
			if err != nil {
				t.Fatalf("reading FIR %d: %v", i, err)
			}
			plain, err := receiver.unprotect(buf[:n])
			if err != nil {
				t.Fatalf("unprotect FIR %d: %v", i, err)
			}
			sawFIR := false
			rtcpPackets(plain, func(packet []byte) {
				if packet[1] == rtcpFullIntraRequest {
					sawFIR = true
				}
			})
			if !sawFIR {
				t.Fatalf("packet %d missing FIR payload", i)
			}
		}
	})

	t.Run("keyframe channel respects RTT-scaled interval in receiveVideo", func(t *testing.T) {
		server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer server.Close()
		conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		reader, ok := udpbatch.New(conn, maxDatagram, readBatchSize)
		if !ok {
			t.Skip("requires batched UDP reader")
		}

		key := make([]byte, masterKeyLength)
		key[0] = 31
		s := NewStream(StreamConfig{
			Offer: &Offer{},
			Sink:  streamTestSink{stopped: make(chan error, 1)},
			RoundTrip: func() (time.Duration, bool) {
				return 500 * time.Millisecond, true // effective interval = 750ms
			},
		})
		s.video = &leg{
			conn:      conn,
			reader:    reader,
			localSSRC: 0x33334444,
			srtp:      newSRTPReceiver(key),
			reports:   newSRTCPReceiver(key),
			sender:    newSRTCPSender(key),
			sources:   make(map[uint32]*receptionStats),
		}
		s.wg.Add(1)
		go s.receiveVideo(s.video)
		defer s.Close()

		// First request fires immediately.
		s.RequestKeyframe()
		buf := make([]byte, 2048)
		if err := server.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
			t.Fatal(err)
		}
		if _, _, err := server.ReadFromUDP(buf); err != nil {
			t.Fatalf("did not receive initial FIR: %v", err)
		}

		// Repeated decoder sync retries well inside the 750ms effective interval must be throttled.
		time.Sleep(50 * time.Millisecond)
		s.RequestKeyframe()
		time.Sleep(50 * time.Millisecond)
		s.RequestKeyframe()

		if err := server.SetReadDeadline(time.Now().Add(250 * time.Millisecond)); err != nil {
			t.Fatal(err)
		}
		if n, _, err := server.ReadFromUDP(buf); err == nil {
			t.Fatalf("unexpected throttled FIR transmitted (%d bytes) within 750ms RTT-scaled interval", n)
		} else if ne, ok := err.(net.Error); !ok || !ne.Timeout() {
			t.Fatalf("unexpected UDP read error: %v", err)
		}
		if got := s.Stats().KeyframeRequests; got != 1 {
			t.Fatalf("KeyframeRequests = %d, want 1", got)
		}
	})
}

type asyncVideoSink struct {
	Sink
	units   chan VideoAccessUnit
	stopped chan error
}

func (s asyncVideoSink) VideoFormat(VideoFormat)          {}
func (s asyncVideoSink) VideoAccessUnit(u VideoAccessUnit) { s.units <- u }
func (s asyncVideoSink) StreamStopped(err error)           { s.stopped <- err }

func TestReceiveVideoIdleRequestKeyframeInstantWakeup(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	reader, ok := udpbatch.New(conn, maxDatagram, readBatchSize)
	if !ok {
		t.Skip("requires batched UDP reader")
	}

	master := [masterKeyLength]byte{53}
	keys := deriveSessionKeys(master[:], 0)
	offer := &Offer{}
	offer.options.TilesPerFrame = 1
	offer.options.ImmediatePlayout = true
	sink := asyncVideoSink{
		units:   make(chan VideoAccessUnit, 4),
		stopped: make(chan error, 1),
	}
	s := NewStream(StreamConfig{Offer: offer, Sink: sink})
	s.video = &leg{
		conn:      conn,
		reader:    reader,
		localSSRC: 0x55556666,
		srtp:      newSRTPReceiver(master[:]),
		reports:   newSRTCPReceiver(master[:]),
		sender:    newSRTCPSender(master[:]),
		sources:   make(map[uint32]*receptionStats),
	}
	s.wg.Add(1)
	go s.receiveVideo(s.video)
	defer s.Close()

	// Send a single complete HEVC IDR packet so receiveVideo initializes assembler,
	// delivers the frame, flushes outbox, and transitions to idleReceiveTick (100ms).
	payload := []byte{19 << 1, 1, 0xaa, 0x02}
	pkt := make([]byte, 12+len(payload), 12+len(payload)+authTagLength)
	pkt[0], pkt[1] = 0x80, 0x80|payloadTypeHEVC
	binary.BigEndian.PutUint16(pkt[2:], 1)
	binary.BigEndian.PutUint32(pkt[4:], 24000)
	binary.BigEndian.PutUint32(pkt[8:], 1)
	copy(pkt[12:], payload)
	keys.xorKeyStream(1, 1, pkt[12:])
	wire := append(pkt, keys.rtpTag(pkt, 0)...)
	if _, err := server.WriteToUDPAddrPort(wire, conn.LocalAddr().(*net.UDPAddr).AddrPort()); err != nil {
		t.Fatal(err)
	}
	select {
	case <-sink.units:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for initial video frame")
	}
	// Let receiveVideo re-enter Read() armed with idleReceiveTick (100ms).
	time.Sleep(10 * time.Millisecond)

	start := time.Now()
	s.RequestKeyframe()
	buf := make([]byte, 2048)
	if err := server.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, _, err := server.ReadFromUDP(buf); err != nil {
		t.Fatalf("did not receive FIR after RequestKeyframe: %v", err)
	}
	elapsed := time.Since(start)
	if elapsed >= 50*time.Millisecond {
		t.Fatalf("idle RequestKeyframe wakeup took %v, want < 50ms (must wake immediately instead of waiting idleReceiveTick=%v)", elapsed, idleReceiveTick)
	}
}

func TestDepacketizerAndUnitPoolNoKeyframeRSSRatchet(t *testing.T) {
	t.Run("noteUnitSize caps targetCap at 256KB and keyframes with parameter sets do not raise it", func(t *testing.T) {
		var emitted accessUnit
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			if damaged {
				t.Fatal("unexpected damaged unit")
			}
			emitted = unit
		})
		d.noteUnitSize(16 << 10)
		if d.targetCap != 16<<10 {
			t.Fatalf("targetCap = %d, want %d", d.targetCap, 16<<10)
		}

		// Feed a keyframe with parameter sets (haveParams == true) and a 600KB IDR NAL.
		idrPayload := make([]byte, 600<<10)
		idrPayload[0], idrPayload[1] = 19<<1, 1
		sps := []byte{hevcNALSPS << 1, 1, 0xaa}
		d.push(rtpPacket{marker: false, payloadType: payloadTypeHEVC, sequence: 1, timestamp: 1000, ssrc: 1, payload: sps}, int64(time.Millisecond))
		d.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 2, timestamp: 1000, ssrc: 1, payload: idrPayload}, int64(time.Millisecond))
		if len(emitted.data) < 600<<10 {
			t.Fatalf("keyframe data len = %d, want >= 600KB", len(emitted.data))
		}
		if d.targetCap != 16<<10 {
			t.Fatalf("keyframe with parameter sets ratcheted targetCap to %d, want %d", d.targetCap, 16<<10)
		}

		// Even a huge non-parameter-set unit caps targetCap at maxPFrameTargetCap (256KB).
		d.noteUnitSize(2 << 20)
		if d.targetCap != maxPFrameTargetCap {
			t.Fatalf("capped targetCap = %d, want %d", d.targetCap, maxPFrameTargetCap)
		}
	})

	t.Run("recycleUnitBuffer caps large slots and never evicts small P-frame buffers", func(t *testing.T) {
		assembler := newVideoAssembler(CodecHEVC, 1, true, &poolCheckSink{}, &senderClock{}, func() {})
		for range maxPooledUnitBuffers {
			assembler.recycleUnitBuffer(make([]byte, 0, 32<<10))
		}
		// Recycling large keyframe buffers into a full P-frame pool must NOT evict small buffers.
		for range 4 {
			assembler.recycleUnitBuffer(make([]byte, 0, 1<<20))
		}
		for i, buf := range assembler.unitPool {
			if cap(buf) > largePooledUnitBytes {
				t.Fatalf("slot %d evicted small P-frame buffer for large %d-byte buffer", i, cap(buf))
			}
		}

		// In an empty pool, retain at most maxLargePooledUnitBuffers (2) large buffers.
		assembler2 := newVideoAssembler(CodecHEVC, 1, true, &poolCheckSink{}, &senderClock{}, func() {})
		for range 6 {
			assembler2.recycleUnitBuffer(make([]byte, 0, 1<<20))
		}
		if len(assembler2.unitPool) != maxLargePooledUnitBuffers {
			t.Fatalf("large buffers retained = %d, want %d", len(assembler2.unitPool), maxLargePooledUnitBuffers)
		}
	})
}

type countWarnHandler struct {
	warns atomic.Int64
}

func (h *countWarnHandler) Enabled(context.Context, slog.Level) bool { return true }
func (h *countWarnHandler) Handle(_ context.Context, r slog.Record) error {
	if r.Level >= slog.LevelWarn {
		h.warns.Add(1)
	}
	return nil
}
func (h *countWarnHandler) WithAttrs([]slog.Attr) slog.Handler { return h }
func (h *countWarnHandler) WithGroup(string) slog.Handler      { return h }

type fakeOversizedReader struct {
	dropped atomic.Uint64
}

func (r *fakeOversizedReader) Read() ([][]byte, error)  { return nil, nil }
func (r *fakeOversizedReader) Release()                 {}
func (r *fakeOversizedReader) DroppedOversized() uint64 { return r.dropped.Load() }

func TestStreamOversizedDropRateLimitedWarning(t *testing.T) {
	handler := &countWarnHandler{}
	s := NewStream(StreamConfig{Logger: slog.New(handler)})
	reader := &fakeOversizedReader{}
	target := &leg{reader: reader}
	t0 := time.Unix(100, 0)

	s.checkOversizedDrops(target, "video", t0)
	if got := handler.warns.Load(); got != 0 {
		t.Fatalf("warns before any drop = %d, want 0", got)
	}

	reader.dropped.Store(1)
	s.checkOversizedDrops(target, "video", t0)
	if got := handler.warns.Load(); got != 1 {
		t.Fatalf("warns after first drop = %d, want 1", got)
	}

	// Additional drops within 5s window are rate-limited.
	reader.dropped.Store(5)
	s.checkOversizedDrops(target, "video", t0.Add(4*time.Second))
	if got := handler.warns.Load(); got != 1 {
		t.Fatalf("warns within 5s window = %d, want 1", got)
	}

	// Once 5s passes, the accumulated drops are logged.
	s.checkOversizedDrops(target, "video", t0.Add(oversizedDropWarnInterval))
	if got := handler.warns.Load(); got != 2 {
		t.Fatalf("warns after 5s window = %d, want 2", got)
	}
}

func BenchmarkVideoAssemblerPooled(b *testing.B) {
	const fragments, payloadSize = 48, 1200
	var packets [fragments]rtpPacket
	for i := range packets {
		payload := make([]byte, payloadSize)
		payload[0], payload[1], payload[2] = hevcNALFragment<<1, 1, 19
		if i == 0 {
			payload[2] |= 0x80
		}
		if i == fragments-1 {
			payload[2] |= 0x40
			payload[payloadSize-1] = 0x02
		}
		packets[i] = rtpPacket{
			marker:      i == fragments-1,
			payloadType: payloadTypeHEVC,
			ssrc:        1,
			payload:     payload,
		}
	}
	sink := &poolCheckSink{}
	assembler := newVideoAssembler(CodecHEVC, 1, true, sink, &senderClock{}, func() {})
	var seq uint16
	var ts uint32
	b.SetBytes(fragments * payloadSize)
	for b.Loop() {
		now := int64(ts) * int64(time.Microsecond)
		for i := range packets {
			pkt := packets[i]
			pkt.sequence = seq + uint16(i)
			pkt.timestamp = ts
			assembler.push(pkt, now)
		}
		seq += fragments
		ts += 3000
	}
}
