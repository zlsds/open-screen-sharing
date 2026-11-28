package media

import (
	"errors"
	"net"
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

func TestStreamRestartsAfterVideoHeartbeatStops(t *testing.T) {
	now := time.Unix(100, 0)
	restarts := 0
	stream := NewStream(StreamConfig{Restart: func() bool {
		restarts++
		return true
	}})
	video := &leg{heard: true, heardSenderReport: true, lastHeardAt: now.Add(-senderReportSilenceLimit)}
	stream.answeredAt = now.Add(-time.Minute)

	if stream.checkVideoSilence(video, nil, now) || restarts != 0 {
		t.Fatal("restarted before the heartbeat threshold elapsed")
	}
	now = now.Add(time.Millisecond)
	if stream.checkVideoSilence(video, nil, now) || restarts != 1 || stream.restarts != 1 {
		t.Fatalf("expected one restart without stopping, got %d callbacks and %d attempts", restarts, stream.restarts)
	}
	if video.heard || video.lastHeardAt != now || !stream.answeredAt.IsZero() {
		t.Fatal("restart did not reset the video receive state")
	}
	if stream.checkVideoSilence(video, nil, now.Add(time.Minute)) || restarts != 1 {
		t.Fatal("restarted again while waiting for a new answer")
	}
}

func TestStreamFIRDetectsSilentVideoWithoutSenderReports(t *testing.T) {
	now := time.Unix(100, 0)
	restarts := 0
	stream := NewStream(StreamConfig{Restart: func() bool {
		restarts++
		return true
	}})
	video := &leg{heard: true, lastHeardAt: now.Add(-2 * restartLimit)}
	assembler := &videoAssembler{awaitingSync: true}
	stream.firstKeyframeRequest = now

	if stream.checkVideoSilence(video, assembler, now) || restarts != 0 {
		t.Fatal("restarted before the FIR had time to arrive")
	}
	now = now.Add(restartLimit + time.Millisecond)
	video.lastHeardAt = now.Add(-time.Millisecond)
	if stream.checkVideoSilence(video, assembler, now) || restarts != 0 {
		t.Fatal("restarted despite receiving a recent video-leg packet")
	}
	now = now.Add(restartLimit)
	// Automatic FIR retries cannot extend the deadline for the first request.
	stream.lastKeyframeRequest = now
	if stream.checkVideoSilence(video, assembler, now) || restarts != 1 {
		t.Fatalf("expected one restart after both timeouts, got %d", restarts)
	}
}

func TestStreamStopsWhenSilentRestartFailsOrExhaustsAttempts(t *testing.T) {
	for _, acceptsRestart := range []bool{true, false} {
		name := "rejected"
		if acceptsRestart {
			name = "exhausted"
		}
		t.Run(name, func(t *testing.T) {
			sink := streamTestSink{stopped: make(chan error, 1)}
			restarts := 0
			stream := NewStream(StreamConfig{Sink: sink, Restart: func() bool {
				restarts++
				return acceptsRestart
			}})
			now := time.Unix(100, 0)
			video := &leg{heard: true, heardSenderReport: true, lastHeardAt: now.Add(-time.Minute)}

			stopped := stream.checkVideoSilence(video, nil, now)
			if acceptsRestart {
				for range restartAttempts - 1 {
					if stopped {
						t.Fatal("stopped before using the restart budget")
					}
					stream.answeredAt = now // A new answer arrives, but media remains blackholed.
					now = now.Add(restartLimit + time.Millisecond)
					stopped = stream.checkVideoSilence(video, nil, now)
				}
				if stopped || restarts != restartAttempts {
					t.Fatalf("expected %d attempted restarts, got %d, stopped = %v", restartAttempts, restarts, stopped)
				}
				stream.answeredAt = now
				stopped = stream.checkVideoSilence(video, nil, now.Add(restartLimit+time.Millisecond))
			}
			if !stopped {
				t.Fatal("stream did not stop")
			}
			select {
			case err := <-sink.stopped:
				if !errors.Is(err, ErrStreamSilent) {
					t.Fatalf("StreamStopped error = %v, want %v", err, ErrStreamSilent)
				}
			case <-time.After(time.Second):
				t.Fatal("stream did not notify the sink")
			}
			if acceptsRestart && restarts != restartAttempts || !acceptsRestart && restarts != 1 {
				t.Fatalf("wrong number of restart callbacks: %d", restarts)
			}
		})
	}
}

func TestStreamVideoHeartbeatsKeepIdleDisplayAlive(t *testing.T) {
	now := time.Unix(100, 0)
	stream := NewStream(StreamConfig{Restart: func() bool {
		t.Error("restarted a stationary display")
		return true
	}})
	key := make([]byte, 32+sessionSaltLength)
	video := &leg{reports: newSRTCPReceiver(key), heard: true, lastHeardAt: now}
	audio := &leg{reports: newSRTCPReceiver(key)}
	sender := newSRTCPSender(key)
	sr := make([]byte, 28)
	copy(sr, []byte{0x80, rtcpSenderReport, 0, 6, 0, 0, 0, 1})

	if !stream.handleReports(audio, sender.appendProtected(nil, sr), now) {
		t.Fatal("failed to authenticate an audio Sender Report")
	}
	rr := appendReceiverReport(nil, 1, nil, now)
	if !stream.handleReports(video, sender.appendProtected(nil, rr), now) || video.heardSenderReport {
		t.Fatal("video Receiver Report or audio Sender Report counted as a video Sender Report")
	}
	now = now.Add(2 * senderReportSilenceLimit)
	if stream.checkVideoSilence(video, nil, now) || stream.restarts != 0 {
		t.Fatal("restarted before observing a video Sender Report")
	}
	for range 6 {
		now = now.Add(2 * time.Second)
		if !stream.handleReports(video, sender.appendProtected(nil, sr), now) || !video.heardSenderReport {
			t.Fatal("video Sender Report was not recorded")
		}
		if stream.checkVideoSilence(video, nil, now) || stream.restarts != 0 {
			t.Fatal("restarted despite video Sender Report heartbeats")
		}
	}
	if got := stream.Stats().SenderReports; got != 7 {
		t.Fatalf("SenderReports = %d, want 7", got)
	}
}

func TestStreamSuppressesSilenceDuringDisplayTransitions(t *testing.T) {
	for _, state := range []string{"asleep", "restart expected"} {
		t.Run(state, func(t *testing.T) {
			now := time.Unix(100, 0)
			stream := NewStream(StreamConfig{Restart: func() bool {
				t.Error("requested media restart during a display transition")
				return true
			}})
			video := &leg{heard: true, heardSenderReport: true, lastHeardAt: now.Add(-time.Minute)}
			assembler := &videoAssembler{awaitingSync: true}
			stream.firstKeyframeRequest = now.Add(-time.Minute)
			stream.displaysAsleep = state == "asleep"
			stream.restartExpected = state == "restart expected"
			if stream.checkVideoSilence(video, assembler, now) || stream.restarts != 0 {
				t.Fatal("recognized a blackhole during a display transition")
			}
		})
	}
}

func TestStreamMergesDecoderFIRDuringSyncRecovery(t *testing.T) {
	receiver, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer receiver.Close()
	conn, err := net.DialUDP("udp4", nil, receiver.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	stream := NewStream(StreamConfig{})
	video := &leg{conn: conn, sender: newSRTCPSender(make([]byte, 32+sessionSaltLength))}
	assembler := &videoAssembler{awaitingSync: true, stalledSince: 123}
	stream.requestKeyframe(video, keyframeInterval)
	stream.requestDecoderKeyframe(video, assembler)
	if got := video.sender.index; got != 1 || assembler.stalledSince != 123 {
		t.Fatalf("decoder FIR was not merged: sent %d packets, stalledSince = %d", got, assembler.stalledSince)
	}

	stream.lastKeyframeRequest = time.Now().Add(-keyframeMergeInterval)
	stream.requestDecoderKeyframe(video, assembler)
	if got := video.sender.index; got != 2 || assembler.stalledSince != 0 {
		t.Fatalf("expected decoder FIR after merge interval: sent %d packets, stalledSince = %d", got, assembler.stalledSince)
	}

	assembler.awaitingSync = false
	stream.requestDecoderKeyframe(video, assembler)
	if got := video.sender.index; got != 3 || !assembler.awaitingSync {
		t.Fatalf("expected immediate FIR outside recovery: sent %d packets, awaitingSync = %v", got, assembler.awaitingSync)
	}
}
