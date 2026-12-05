package media

import (
	"errors"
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
