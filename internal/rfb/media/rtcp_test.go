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
		t.Fatalf("post-duplicate sample state = (send.last=%d, recv.last=%d), want (1600, 51)", est.send.last, est.receive.last)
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
