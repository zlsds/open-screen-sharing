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
			name:    "same batch reordered",
			packets: []packet{{1, 100, 0}, {1, 103, 0}, {1, 102, 0}, {1, 101, 0}},
			reports: []report{{0, 0}, {grace, 0}},
		},
		{
			name:    "reordered after an intervening report",
			packets: []packet{{1, 100, 0}, {1, 102, 0}, {1, 101, grace / 2}},
			reports: []report{{time.Millisecond, 0}, {grace, 0}},
		},
		{
			name:    "longest remaining run",
			packets: []packet{{1, 100, 0}, {1, 108, 0}, {1, 103, time.Millisecond}, {1, 105, time.Millisecond}},
			reports: []report{{grace - time.Millisecond, 0}, {grace, 2}, {2 * grace, 0}},
		},
		{
			name:    "sequence rollover with reordering and loss",
			packets: []packet{{1, 65533, 0}, {1, 2, 0}, {1, 65534, time.Millisecond}, {1, 1, time.Millisecond}},
			reports: []report{{grace, 2}, {2 * grace, 0}},
		},
		{
			name:    "sources track gaps independently",
			packets: []packet{{1, 100, 0}, {1, 103, 0}, {2, 101, time.Millisecond}, {2, 102, time.Millisecond}},
			reports: []report{{grace, 2}},
		},
		{
			name:    "new gap keeps its own grace",
			packets: []packet{{1, 100, 0}, {1, 102, 0}, {1, 108, grace / 2}},
			reports: []report{{grace, 1}, {grace + grace/2, 5}, {2 * grace, 0}},
		},
		{
			name:    "large jump with evicted prefix",
			packets: []packet{{1, 100, 0}, {1, 166, 0}, {1, 106, time.Millisecond}},
			reports: []report{{2 * time.Millisecond, 2}, {grace, 15}, {2 * grace, 0}},
		},
		{
			name:    "large jump saturates wire field without wrapping",
			packets: []packet{{1, 65500, 0}, {1, 32731, 0}},
			reports: []report{{0, 15}, {grace, 15}, {2 * grace, 0}},
		},
		{
			name:    "evicted run joins eligible packets inside window",
			packets: []packet{{1, 100, 0}, {1, 104, 0}, {1, 165, time.Millisecond}},
			reports: []report{{time.Millisecond, 1}, {grace, 3}},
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
