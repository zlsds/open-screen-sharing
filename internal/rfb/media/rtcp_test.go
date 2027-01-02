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

func TestRateFeedbackFirstIntervalBurstLossCap(t *testing.T) {
	const grace = rateLossReorderGrace
	tests := []struct {
		name string
		lost uint16
		want uint16
	}{
		{name: "small burst reported unchanged", lost: 3, want: 3},
		{name: "six packet burst reported in full", lost: 6, want: 6},
		{name: "twelve packet burst capped at eight", lost: 12, want: 8},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			epoch := time.Unix(100, 0)
			feedback := newRateFeedback(epoch)
			feedback.videoArrived = true
			feedback.record(1, 100, 1234, epoch)
			feedback.record(1, 101+test.lost, 1234, epoch)

			data, ok := feedback.appendReport(nil, 123, epoch.Add(grace))
			if !ok {
				t.Fatal("no RCTL report generated")
			}
			if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != test.want {
				t.Fatalf("first-interval burstLoss = %d, want %d", got, test.want)
			}
		})
	}

	t.Run("consecutive twelve packet burst reported in full", func(t *testing.T) {
		epoch := time.Unix(100, 0)
		feedback := newRateFeedback(epoch)
		feedback.videoArrived = true
		feedback.record(1, 100, 1234, epoch)
		feedback.record(1, 113, 1234, epoch)

		data, ok := feedback.appendReport(nil, 123, epoch.Add(grace))
		if !ok {
			t.Fatal("no first RCTL report generated")
		}
		if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 8 {
			t.Fatalf("first-interval burstLoss = %d, want 8", got)
		}

		feedback.record(1, 126, 1234, epoch.Add(10*time.Millisecond))
		data, ok = feedback.appendReport(nil, 123, epoch.Add(10*time.Millisecond+grace))
		if !ok {
			t.Fatal("no second RCTL report generated")
		}
		if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 12 {
			t.Fatalf("consecutive burstLoss = %d, want 12", got)
		}
	})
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

func TestOWRDEstimatorStaticPauseResetRecovery(t *testing.T) {
	var est owrdEstimator
	const stepMs = 1000.0 / 60.0
	ts := uint32(24000)
	arrival := 100.0

	// Steady 60fps to establish send.step ~ 400 ticks (16.67ms).
	for range 60 {
		est.sample(ts, videoClockRate, arrival)
		ts += 400
		arrival += stepMs
	}
	est.send.wraps = 3 // Verify wraps are preserved across reset.

	// Simulate a >167ms static pause (500ms = 12000 ticks at 24 kHz) where both
	// send and receive advance together, then resume 60fps.
	ts += 12000
	arrival += 500.0
	for range owrdResetAfter + 40 {
		est.sample(ts, videoClockRate, arrival)
		ts += 400
		arrival += stepMs
	}

	if est.send.wraps != 3 {
		t.Fatalf("send.wraps = %d, want 3 preserved across reset", est.send.wraps)
	}
	if est.send.spike {
		t.Fatal("send.spike remained stuck true after static pause reset (infinite reset loop)")
	}
	if !est.hasLag {
		t.Fatal("estimator did not recover and re-anchor lag after static pause reset")
	}

	// Inject a real 40ms queuing delay after recovery; OWRD must climb above 0.
	for range 10 {
		est.sample(ts, videoClockRate, arrival+40.0)
		ts += 400
		arrival += stepMs
	}
	if est.value < 0.015 {
		t.Fatalf("post-pause OWRD under 40ms queuing = %v, want >= 0.015s", est.value)
	}
}

func TestOWRDEstimatorZeroTimestampAndZeroLagFirstSpike(t *testing.T) {
	t.Run("timestamp 0 anchors both clocks cleanly", func(t *testing.T) {
		var est owrdEstimator
		est.sample(0, videoClockRate, 100.0)
		if !est.send.started || !est.receive.started {
			t.Fatalf("ts=0 failed to anchor clocks: send.started=%v recv.started=%v", est.send.started, est.receive.started)
		}
		est.sample(400, videoClockRate, 100.0+1000.0/60.0)
		if !est.hasLag || !est.send.hasSeen {
			t.Fatalf("second sample after ts=0 did not initialize lag: hasLag=%v hasSeen=%v", est.hasLag, est.send.hasSeen)
		}
		// Wrap across 0 cleanly without re-triggering first-seen sentinel.
		est.sample(800, videoClockRate, 100.0+2000.0/60.0)
		if est.send.last != 800 {
			t.Fatalf("send.last = %d, want 800", est.send.last)
		}
	})

	t.Run("steady lag==0 does not re-seed long average on first spike", func(t *testing.T) {
		var est owrdEstimator
		// 3000 ticks at 24 kHz = 125.0 ms = 0.125 s (exact in binary float64 so lag == 0.0).
		const stepTicks = 3000
		const stepMs = 125.0
		for i := range 5 {
			est.sample(uint32(1000+i*stepTicks), videoClockRate, 100.0+float64(i)*stepMs)
		}
		if !est.hasLag || est.short != 0 || est.long != 0 {
			t.Fatalf("steady zero-lag baseline unexpected: hasLag=%v short=%v long=%v", est.hasLag, est.short, est.long)
		}
		// First queuing spike (+50ms): must NOT re-seed est.long = 0.05!
		est.sample(1000+5*stepTicks, videoClockRate, 100.0+5*stepMs+50.0)
		if est.value <= 0.004 {
			t.Fatalf("first spike after lag==0 was swallowed: OWRD=%v (short=%v long=%v), want > 0.004s", est.value, est.short, est.long)
		}
	})
}

func TestRateLossWindowSplitAtCapacityPreservesGrace(t *testing.T) {
	setupFull := func(t *testing.T) *rateLossWindow {
		t.Helper()
		w := &rateLossWindow{highest: 100}
		// Slot 0 has gap [101..105] (count=5) created at t=1ms.
		w.record(106, time.Millisecond)
		seq := uint16(106)
		// Remaining 63 slots have 1-packet gaps created later (t=20ms) so at
		// t = 1ms + rateLossReorderGrace only slot 0's split halves have expired.
		for range maxRateLossGaps - 1 {
			seq += 2
			w.record(seq, 20*time.Millisecond)
		}
		if w.gapLen != maxRateLossGaps {
			t.Fatalf("gapLen = %d, want %d", w.gapLen, maxRateLossGaps)
		}
		// Receive packet 102 inside gap [101..105]: splits into left [101] and
		// overflow right-half [103..105] with original timestamp 1ms.
		w.record(102, 3*time.Millisecond)
		return w
	}

	t.Run("right-half arriving within grace reports zero loss", func(t *testing.T) {
		w := setupFull(t)
		// Still within grace: must report 0 loss.
		if got := w.takeBurst(4*time.Millisecond, rateLossReorderGrace); got != 0 {
			t.Fatalf("takeBurst within grace = %d, want 0", got)
		}
		// All packets of the split gap arrive (out of order) before grace expires.
		w.record(104, 8*time.Millisecond)
		w.record(105, 10*time.Millisecond)
		w.record(103, 12*time.Millisecond)
		w.record(101, 14*time.Millisecond)
		// After slot 0's grace expires (other slots at 20ms are still within grace):
		if got := w.takeBurst(time.Millisecond+rateLossReorderGrace, rateLossReorderGrace); got != 0 {
			t.Fatalf("takeBurst after all split packets arrived = %d, want 0", got)
		}
	})

	t.Run("missing right-half reports burst only after grace expires", func(t *testing.T) {
		w := setupFull(t)
		w.record(101, 4*time.Millisecond)
		// Before grace expires, right-half [103..105] must NOT be reported yet.
		if got := w.takeBurst(rateLossReorderGrace, rateLossReorderGrace); got != 0 {
			t.Fatalf("takeBurst before grace expiry = %d, want 0", got)
		}
		// Once grace expires (1ms + grace), right-half [103..105] reports burst == 3.
		if got := w.takeBurst(time.Millisecond+rateLossReorderGrace, rateLossReorderGrace); got != 3 {
			t.Fatalf("takeBurst after grace expiry = %d, want 3", got)
		}
	})

	t.Run("partial right-half arrival splits burst accurately", func(t *testing.T) {
		w := setupFull(t)
		w.record(101, 4*time.Millisecond)
		w.record(104, 6*time.Millisecond) // leaves 103 and 105 missing -> max contiguous burst = 1
		if got := w.takeBurst(time.Millisecond+rateLossReorderGrace, rateLossReorderGrace); got != 1 {
			t.Fatalf("takeBurst with middle packet received = %d, want 1", got)
		}
	})

	t.Run("128-packet split right-half arriving within grace reports zero loss", func(t *testing.T) {
		w := &rateLossWindow{highest: 100}
		// Slot 0 has 130-packet gap [101..230] created at t=1ms.
		w.record(231, time.Millisecond)
		seq := uint16(231)
		for range maxRateLossGaps - 1 {
			seq += 2
			w.record(seq, 20*time.Millisecond)
		}
		// Packet 102 splits slot 0 into [101] and 128-packet right-half [103..230].
		w.record(102, 3*time.Millisecond)
		w.record(101, 4*time.Millisecond)
		for s := uint16(230); s >= 103; s-- {
			w.record(s, 10*time.Millisecond)
		}
		if got := w.takeBurst(time.Millisecond+rateLossReorderGrace, rateLossReorderGrace); got != 0 {
			t.Fatalf("takeBurst after all 128 split packets arrived within grace = %d, want 0", got)
		}
	})
}

func TestRateFeedbackStaleWindowClearsOldLossGaps(t *testing.T) {
	epoch := time.Unix(100, 0)
	feedback := newRateFeedback(epoch)
	feedback.videoArrived = true
	feedback.lossStreak = 2
	// Create a gap [101, 102] before a long silence.
	feedback.record(1, 100, 1000, epoch)
	feedback.record(1, 103, 1000, epoch)

	// Report after stale window must return false and clear stale loss state.
	if _, ok := feedback.appendReport(nil, 123, epoch.Add(rateFeedbackStaleWindow+time.Millisecond)); ok {
		t.Fatal("expected stale appendReport to return false")
	}
	if feedback.lossStreak != 0 {
		t.Fatalf("lossStreak after stale window = %d, want 0", feedback.lossStreak)
	}
	if w := feedback.sequences[1]; w.gapLen != 0 || len(w.extra) != 0 {
		t.Fatalf("stale loss gaps were not cleared: gapLen=%d extra=%d", w.gapLen, len(w.extra))
	}

	// Resume video after silence: next sequential packet must report zero burst loss.
	resumed := epoch.Add(2 * time.Minute)
	feedback.record(1, 104, 2000, resumed)
	data, ok := feedback.appendReport(nil, 123, resumed.Add(rateLossReorderGrace))
	if !ok {
		t.Fatal("expected RCTL report after resume")
	}
	if got := binary.BigEndian.Uint16(data[28:]) >> 12; got != 0 {
		t.Fatalf("burstLoss leaked from stale window after resume = %d, want 0", got)
	}
}

func TestRateFeedbackCongestionAdvisoryBurstFloorAndStaleBypass(t *testing.T) {
	epoch := time.Unix(200, 0)
	feedback := newRateFeedback(epoch)
	feedback.videoArrived = true
	feedback.record(1, 10, 24000, epoch)
	feedback.record(1, 11, 24400, epoch.Add(16*time.Millisecond))

	// Level 1 (CongestionElevated): applies OWRD floor + gentle advisoryBurstFloor=1,
	// while still honoring stale window on idle.
	feedback.setCongestionSignal(28*time.Millisecond, 1, false)
	data, ok := feedback.appendReport(nil, 42, epoch.Add(40*time.Millisecond))
	if !ok {
		t.Fatal("expected RCTL report under CongestionElevated")
	}
	if burst := binary.BigEndian.Uint16(data[28:]) >> 12; burst != 1 {
		t.Fatalf("CongestionElevated burstLoss = %d, want 1", burst)
	}
	if packedDelay := binary.BigEndian.Uint16(data[26:]); packedDelay < 200 {
		t.Fatalf("CongestionElevated packed OWRD = %d, want >= 200 (~28ms)", packedDelay)
	}
	// Past stale window under Level 1 (not active): suppressed as idle.
	if _, ok := feedback.appendReport(nil, 42, epoch.Add(rateFeedbackStaleWindow+50*time.Millisecond)); ok {
		t.Fatal("expected stale report under non-active Level 1 to be suppressed")
	}

	// Level 2 (CongestionActive): applies OWRD floor + advisoryBurstFloor=2..3
	// AND bypasses 250ms rateFeedbackStaleWindow so Apple RCTL keeps receiving backoff signals.
	feedback.setCongestionSignal(80*time.Millisecond, 3, true)
	data, ok = feedback.appendReport(nil, 42, epoch.Add(rateFeedbackStaleWindow+200*time.Millisecond))
	if !ok {
		t.Fatal("expected active congestion to keep emitting RCTL past stale window")
	}
	if burst := binary.BigEndian.Uint16(data[28:]) >> 12; burst != 3 {
		t.Fatalf("CongestionActive burstLoss = %d, want 3", burst)
	}
	if packedDelay := binary.BigEndian.Uint16(data[26:]); packedDelay < 600 {
		t.Fatalf("CongestionActive packed OWRD = %d, want >= 600 (~80ms)", packedDelay)
	}

	// Clearing congestion restores normal stale suppression.
	feedback.setCongestionSignal(0, 0, false)
	if _, ok := feedback.appendReport(nil, 42, epoch.Add(rateFeedbackStaleWindow+250*time.Millisecond)); ok {
		t.Fatal("expected cleared congestion signal to restore stale suppression")
	}
}
