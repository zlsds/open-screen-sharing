package media

import (
	"bytes"
	"errors"
	"fmt"
	"syscall"
	"testing"
	"time"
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
