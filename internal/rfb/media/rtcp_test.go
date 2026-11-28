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
			name:    "high-rate traffic does not prematurely evict reordered gap",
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
