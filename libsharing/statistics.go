package libsharing

import (
	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
)

type Statistics struct {
	RoundTripMilliseconds float64
	RoundTripKnown        bool

	ReceivedBytes int64

	Encoding string

	HighPerformance bool

	UDP             bool
	Packets         int64
	PacketsExpected int64

	VideoLosses int64

	// Local fork extensions
	KeyframeRequests        int64
	VideoLatePackets        int64
	OneWayDelayMilliseconds float64

	// Plan A Anti-Loss Relay diagnostics
	RelayActive       bool
	RelayFECRecovered int64
	RelayRTXRecovered int64
}

func (s *Session) Statistics() Statistics {
	var statistics Statistics
	if encoding := s.pictureEncoding.Load(); encoding != 0 {
		statistics.Encoding = rfb.Encoding(encoding - 1).String()
	}
	connected, err := s.connectedRemote()
	if err != nil {
		return statistics
	}
	connected.statistics(&statistics)
	return statistics
}

func (r rfbRemote) statistics(statistics *Statistics) {
	info := r.Statistics()
	statistics.ReceivedBytes = int64(info.ReceivedBytes)
	if info.RoundTripKnown {
		statistics.RoundTripMilliseconds = float64(info.RoundTrip.Microseconds()) / 1000
		statistics.RoundTripKnown = true
	}
	stream := r.MediaStream()
	if stream == nil {
		return
	}
	if info.RoundTripKnown && info.RoundTrip > 0 {
		stream.SetRoundTrip(info.RoundTrip)
	}
	streamStatistics := stream.Stats()
	statistics.ReceivedBytes += int64(streamStatistics.VideoBytes + streamStatistics.AudioBytes)
	statistics.HighPerformance = true
	statistics.UDP = true
	statistics.Packets = int64(streamStatistics.VideoPackets)
	statistics.PacketsExpected = int64(streamStatistics.VideoPacketsExpected)
	statistics.VideoLosses = int64(streamStatistics.VideoLosses)
	statistics.KeyframeRequests = int64(streamStatistics.KeyframeRequests)
	statistics.VideoLatePackets = int64(streamStatistics.VideoLatePackets)
	statistics.OneWayDelayMilliseconds = float64(streamStatistics.OneWayDelay.Microseconds()) / 1000
	statistics.RelayActive = streamStatistics.RelayActive
	statistics.RelayFECRecovered = int64(streamStatistics.RelayFECRecovered)
	statistics.RelayRTXRecovered = int64(streamStatistics.RelayRTXRecovered)
}
