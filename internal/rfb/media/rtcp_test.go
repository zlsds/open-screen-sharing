package media

import (
	"encoding/binary"
	"testing"
	"time"
)

func TestRateFeedbackBurstLoss(t *testing.T) {
	const grace = rateLossReorderGrace
	type packet struct {
		ssrc     uint32
		sequence uint16
		arrival  time.Duration
	}
	type report struct {
		at   time.Duration
		want uint16
	}
	tests := []struct {
		name    string
		packets []packet
		reports []report
	}{
		{
			name:    "reordering within grace reports zero loss",
			packets: []packet{{1, 100, 0}, {1, 102, 0}, {1, 101, grace / 2}},
			reports: []report{{time.Millisecond, 0}, {grace, 0}},
		},
		{
			name:    "expired gap reports longest burst across rollover",
			packets: []packet{{1, 65533, 0}, {1, 2, 0}, {1, 65534, time.Millisecond}, {1, 1, time.Millisecond}},
			reports: []report{{grace - time.Millisecond, 0}, {grace, 2}, {2 * grace, 0}},
		},
		{
			name: "high-rate traffic does not prematurely evict reordered gap",
			packets: append(append([]packet{{1, 100, 0}}, func() []packet {
				out := make([]packet, 0, 120)
				for i := uint16(102); i < 222; i++ {
					out = append(out, packet{1, i, time.Millisecond})
				}
				return out
			}()...), packet{1, 101, grace / 2}),
			reports: []report{{grace / 4, 0}, {grace, 0}},
		},
		{
			name:    "sources track gaps independently",
			packets: []packet{{1, 100, 0}, {1, 103, 0}, {2, 101, time.Millisecond}, {2, 102, time.Millisecond}},
			reports: []report{{grace, 2}},
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			epoch := time.Unix(100, 0)
			feedback := newRateFeedback(epoch)
			feedback.videoArrived = true
			next := 0
			for _, report := range test.reports {
				for next < len(test.packets) && test.packets[next].arrival <= report.at {
					packet := test.packets[next]
					feedback.record(packet.ssrc, packet.sequence, 1234, epoch.Add(packet.arrival))
					next++
				}
				data, ok := feedback.appendReport(nil, 123, epoch.Add(report.at))
				if !ok {
					t.Fatal("no RCTL report generated")
				}
				if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != report.want {
					t.Errorf("burstLoss at %v = %d, want %d", report.at, got, report.want)
				}
			}
		})
	}
}

func TestRateFeedbackRestartDiscardsPendingLoss(t *testing.T) {
	epoch := time.Unix(100, 0)
	feedback := newRateFeedback(epoch)
	feedback.record(1, 100, 100, epoch)
	feedback.record(1, 103, 101, epoch)
	feedback.restart()
	feedback.record(1, 104, 102, epoch)
	feedback.videoArrived = true
	data, ok := feedback.appendReport(nil, 123, epoch.Add(rateLossReorderGrace))
	if !ok || binary.BigEndian.Uint16(data[28:])>>12 != 0 {
		t.Fatalf("pending loss leaked across restart: %x", data)
	}
}

func TestRateFeedbackOWRDAdaptiveReorderGrace(t *testing.T) {
	t.Run("elevated OWRD extends reorder grace without phantom burst loss", func(t *testing.T) {
		epoch := time.Unix(100, 0)
		feedback := newRateFeedback(epoch)
		feedback.videoArrived = true
		feedback.delay.value = 0.030 // 30ms OWRD => grace = 35ms + 30ms = 65ms

		feedback.record(1, 100, 1234, epoch)
		feedback.record(1, 102, 1234, epoch)

		// At +50ms (> 35ms base grace, < 65ms adaptive grace), must report zero burst loss.
		data, ok := feedback.appendReport(nil, 123, epoch.Add(50*time.Millisecond))
		if !ok {
			t.Fatal("no RCTL report generated at 50ms")
		}
		if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 0 {
			t.Fatalf("burstLoss at 50ms with 30ms OWRD = %d, want 0", got)
		}

		// Late reordered packet arrives at +55ms, closing the gap before adaptive grace expires.
		feedback.record(1, 101, 1234, epoch.Add(55*time.Millisecond))
		data, ok = feedback.appendReport(nil, 123, epoch.Add(70*time.Millisecond))
		if !ok {
			t.Fatal("no RCTL report generated at 70ms")
		}
		if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 0 {
			t.Fatalf("burstLoss after gap filled within adaptive grace = %d, want 0", got)
		}
	})

	t.Run("adaptive grace still reports genuine loss after expiry and caps at 95ms", func(t *testing.T) {
		epoch := time.Unix(100, 0)
		feedback := newRateFeedback(epoch)
		feedback.videoArrived = true
		feedback.delay.value = 0.200 // 200ms OWRD => capped at maxRateLossReorderGrace (95ms)

		feedback.record(1, 100, 1234, epoch)
		feedback.record(1, 102, 1234, epoch)

		data, ok := feedback.appendReport(nil, 123, epoch.Add(maxRateLossReorderGrace-time.Millisecond))
		if !ok {
			t.Fatal("no RCTL report generated before cap")
		}
		if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 0 {
			t.Fatalf("burstLoss before capped grace = %d, want 0", got)
		}

		data, ok = feedback.appendReport(nil, 123, epoch.Add(maxRateLossReorderGrace))
		if !ok {
			t.Fatal("no RCTL report generated at cap")
		}
		if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 1 {
			t.Fatalf("burstLoss at capped grace = %d, want 1", got)
		}
	})
}

func TestOWRDEstimatorDuplicateMillisecondPreservesSendState(t *testing.T) {
	var est owrdEstimator
	// Establish base and two steady-state frames.
	est.sample(24000, videoClockRate, 100)
	est.sample(24400, videoClockRate, 117)
	est.sample(24800, videoClockRate, 134)

	beforeSend := est.send
	beforeReceive := est.receive
	beforeValue := est.value

	// Simulate a batched recvmsg_x burst: next frame arrives in the same millisecond (134).
	est.sample(25200, videoClockRate, 134)

	if est.send != beforeSend {
		t.Fatalf("duplicate-ms sample mutated send clock: got %+v, want %+v", est.send, beforeSend)
	}
	if est.receive != beforeReceive {
		t.Fatalf("duplicate-ms sample mutated receive clock: got %+v, want %+v", est.receive, beforeReceive)
	}
	if est.value != beforeValue {
		t.Fatalf("duplicate-ms sample changed OWRD value: got %v, want %v", est.value, beforeValue)
	}

	// Next advancing millisecond must progress cleanly without spike/disorder.
	est.sample(25600, videoClockRate, 151)
	if est.send.last != 1600 || est.receive.last != 51 {
		t.Fatalf("post-duplicate sample state = (send.last=%d, recv.last=%v), want (1600, 51)", est.send.last, est.receive.last)
	}
	if est.send.spike || est.send.disorder != 0 {
		t.Fatalf("unexpected send spike/disorder after duplicate-ms batch: spike=%v disorder=%d", est.send.spike, est.send.disorder)
	}

	// Also verify duplicate ms right after initial base sample does not mutate send.
	var fresh owrdEstimator
	fresh.sample(10000, videoClockRate, 50)
	freshBefore := fresh.send
	fresh.sample(10400, videoClockRate, 50)
	if fresh.send != freshBefore {
		t.Fatalf("initial duplicate-ms sample mutated send clock: got %+v, want %+v", fresh.send, freshBefore)
	}
}

func TestOWRDEstimatorSubMillisecondPrecisionAndSampleReceived(t *testing.T) {
	t.Run("sub-millisecond burst samples advance without quantization sawtooth", func(t *testing.T) {
		var est owrdEstimator
		// 60fps cadence: 400 ticks at 24 kHz = 16.666666... ms.
		for frame := range 120 {
			ts := uint32(24000 + frame*400)
			arrivalMs := 100.0 + float64(frame)*(1000.0/60.0)
			est.sample(ts, videoClockRate, arrivalMs)
		}
		if est.value > 1e-6 {
			t.Fatalf("steady 60fps sub-ms OWRD = %v, want ~0", est.value)
		}

		// Two samples within the same integer millisecond (sub-ms delta) must both register.
		var burst owrdEstimator
		burst.sample(24000, videoClockRate, 100.1)
		burst.sample(24012, videoClockRate, 100.6)
		if burst.send.last != 12 || burst.receive.last < 0.49 || burst.receive.last > 0.51 {
			t.Fatalf("sub-ms burst sample state = (send.last=%d, recv.last=%v), want (12, 0.5)", burst.send.last, burst.receive.last)
		}
	})

	t.Run("sampleReceived includes the sampled packet", func(t *testing.T) {
		epoch := time.Unix(100, 0)
		feedback := newRateFeedback(epoch)
		feedback.videoArrived = true

		// Frame 1: 3 packets with timestamp 24000.
		feedback.record(1, 1, 24000, epoch.Add(1*time.Millisecond))
		data, ok := feedback.appendReport(nil, 7, epoch.Add(2*time.Millisecond))
		if !ok {
			t.Fatal("missing RCTL report after first packet")
		}
		if got := binary.BigEndian.Uint16(data[28:]) & 0xfff; got != 1 {
			t.Fatalf("sampleReceived after packet 1 = %d, want 1", got)
		}
		feedback.record(1, 2, 24000, epoch.Add(2*time.Millisecond))
		feedback.record(1, 3, 24000, epoch.Add(3*time.Millisecond))

		// Frame 2: packet 4 with newer timestamp 24400.
		feedback.record(1, 4, 24400, epoch.Add(17*time.Millisecond))
		data, ok = feedback.appendReport(nil, 7, epoch.Add(18*time.Millisecond))
		if !ok {
			t.Fatal("missing RCTL report after frame 2")
		}
		if got := binary.BigEndian.Uint16(data[28:]) & 0xfff; got != 4 {
			t.Fatalf("sampleReceived after packet 4 = %d, want 4", got)
		}
	})
}

func TestOWRDEstimatorSubMsBurstAndResetRecovery(t *testing.T) {
	t.Run("sub-ms burst followed by 60fps frames does not trigger false spike drops", func(t *testing.T) {
		var est owrdEstimator
		// Coalesced 0.1ms burst at startup.
		est.sample(24000, videoClockRate, 100.0)
		est.sample(24400, videoClockRate, 100.1)
		est.sample(24800, videoClockRate, 100.2)
		est.sample(25200, videoClockRate, 100.3)

		// Resume normal 60fps cadence (16.67ms per frame).
		ts := uint32(25200)
		arrival := 100.3
		for i := range 30 {
			ts += 400
			arrival += 1000.0 / 60.0
			prevLast := est.receive.last
			est.sample(ts, videoClockRate, arrival)
			if est.receive.spike || est.receive.disorder != 0 {
				t.Fatalf("frame %d triggered false spike after sub-ms burst: spike=%v disorder=%d step=%v", i, est.receive.spike, est.receive.disorder, est.receive.step)
			}
			if est.receive.last <= prevLast {
				t.Fatalf("frame %d was falsely dropped: receive.last=%v prev=%v", i, est.receive.last, prevLast)
			}
		}
	})

	t.Run("receive clock spike reset recovers cleanly without stalling for prior uptime", func(t *testing.T) {
		// Case 1: Reset via settled spike after 60s of session uptime.
		var est owrdEstimator
		const stepMs = 1000.0 / 60.0
		ts := uint32(24000)
		arrival := 100.0
		for range 3600 {
			est.sample(ts, videoClockRate, arrival)
			ts += 400
			arrival += stepMs
		}
		if est.receive.last < 50000 {
			t.Fatalf("expected >=50s prior uptime before spike, got receive.last=%v", est.receive.last)
		}
		// Trigger a receive spike (>10x step).
		ts += 400
		est.sample(ts, videoClockRate, arrival+300.0)
		if !est.receive.spike {
			t.Fatal("expected receive spike to be armed")
		}
		// Deliver a packet whose step from seen is smaller than c.step*owrdSettledFactor
		// so the settled-spike branch triggers e.reset().
		ts += 400
		est.sample(ts, videoClockRate, arrival+20.0)
		if est.receive.started || est.receive.last != 0 || est.receive.step != 0 {
			t.Fatalf("receive clock not cleanly zeroed after spike reset: %+v", est.receive)
		}

		// Next samples must re-anchor and advance immediately (not dropped for 60s!).
		postBase := arrival + 400.0
		ts += 400
		est.sample(ts, videoClockRate, postBase)
		ts += 400
		est.sample(ts, videoClockRate, postBase+stepMs)
		ts += 400
		est.sample(ts, videoClockRate, postBase+2*stepMs)
		if !est.receive.started || est.receive.last < 30 || est.receive.last > 40 {
			t.Fatalf("post-reset receive clock failed to recover: %+v", est.receive)
		}
		if est.firstReceive == 0 {
			t.Fatal("post-reset estimator did not accept new OWRD samples")
		}

		// Case 2: Reset via disorder limit (> owrdResetAfter consecutive spike samples).
		var est2 owrdEstimator
		ts2 := uint32(48000)
		arr2 := 1000.0
		for range 120 {
			est2.sample(ts2, videoClockRate, arr2)
			ts2 += 400
			arr2 += stepMs
		}
		// 5-second jump followed by 35 frames triggers disorder > 30 reset.
		arr2 += 5000.0
		for range owrdResetAfter + 5 {
			ts2 += 400
			arr2 += stepMs
			est2.sample(ts2, videoClockRate, arr2)
		}
		// Subsequent steady frames must advance cleanly without stale huge step.
		prevLast := est2.receive.last
		for range 5 {
			ts2 += 400
			arr2 += stepMs
			est2.sample(ts2, videoClockRate, arr2)
		}
		if est2.receive.last <= prevLast {
			t.Fatalf("post-disorder-reset samples did not advance: last=%v prev=%v", est2.receive.last, prevLast)
		}
	})

	t.Run("rejected send sample does not mutate receive clock", func(t *testing.T) {
		var est owrdEstimator
		est.sample(24000, videoClockRate, 100.0)
		est.sample(24400, videoClockRate, 116.67)
		est.sample(24800, videoClockRate, 133.34)

		beforeReceive := est.receive
		// Same RTP timestamp (send.relative returns -1) with advancing arrival time.
		est.sample(24800, videoClockRate, 150.0)
		if est.receive != beforeReceive {
			t.Fatalf("send<0 mutated receive clock: got %+v, want %+v", est.receive, beforeReceive)
		}
	})
}
