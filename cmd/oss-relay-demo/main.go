package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"flag"
	"fmt"
	"math/rand"
	"net"
	"os"
	"os/signal"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

func main() {
	benchFlag := flag.Bool("bench", false, "Run the real-UDP loopback 5-scenario benchmark (default if neither --server nor --client is set)")
	serverFlag := flag.Bool("server", false, "Run Mac-side authenticated control + SenderRelay UDP forwarding daemon")
	clientFlag := flag.Bool("client", false, "Run client-side authenticated control + ReceiverRelay UDP receiver daemon")

	durationFlag := flag.Duration("duration", 3*time.Second, "Per-scenario stream duration for --bench (default 3s = 180 frames at 60fps)")
	controlAddr := flag.String("control-addr", "127.0.0.1:19400", "TCP control channel address for --server / --client")
	udpAddr := flag.String("udp-addr", "", "Local UDP tunnel bind address (--server default 127.0.0.1:19401, --client default 127.0.0.1:19501)")
	upstreamUDP := flag.String("upstream-udp", "127.0.0.1:19402", "Local UDP ingress address on --server (receives opaque SRTP datagrams)")
	downstreamUDP := flag.String("downstream-udp", "", "Optional local UDP target on --client to forward reconstructed SRTP datagrams")
	pskFlag := flag.String("psk", "oss-relay-demo-psk-2025", "Shared PSK for authenticated control channel")
	modeFlag := flag.String("mode", "phase2", "Relay mode for --server/--client: raw, phase1, phase2")
	videoPort := flag.Int("video-port", 50002, "Announced Apple Video1 UDP port in --client mode")
	audioPort := flag.Int("audio-port", 50000, "Announced Apple Audio UDP port in --client mode")

	flag.Parse()

	switch {
	case *serverFlag:
		addr := *udpAddr
		if addr == "" {
			addr = "127.0.0.1:19401"
		}
		if err := runServer(*controlAddr, addr, *upstreamUDP, []byte(*pskFlag), parseMode(*modeFlag)); err != nil {
			fmt.Fprintf(os.Stderr, "server error: %v\n", err)
			os.Exit(1)
		}
	case *clientFlag:
		addr := *udpAddr
		if addr == "" {
			addr = "127.0.0.1:19501"
		}
		if err := runClient(*controlAddr, addr, *downstreamUDP, []byte(*pskFlag), parseMode(*modeFlag), uint16(*videoPort), uint16(*audioPort)); err != nil {
			fmt.Fprintf(os.Stderr, "client error: %v\n", err)
			os.Exit(1)
		}
	default:
		_ = *benchFlag
		if err := runBenchmark(*durationFlag); err != nil {
			fmt.Fprintf(os.Stderr, "benchmark failed: %v\n", err)
			os.Exit(1)
		}
	}
}

func parseMode(s string) relay.RelayMode {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "raw":
		return relay.ModeRaw
	case "phase1", "rtx":
		return relay.ModePhase1RTX
	default:
		return relay.ModePhase2FECRTX
	}
}

// ---------------------------------------------------------------------------
// Real-UDP Loopback Lossy Channel Emulator (Gilbert-Elliott + Congestion Ramp)
// ---------------------------------------------------------------------------

type channelProfile struct {
	Name        string
	RTT         time.Duration
	Jitter      time.Duration
	RandomLoss  float64 // Used when Bursty == false and CongestionSpike == false
	Bursty      bool    // Gilbert-Elliott 2-state Markov burst model
	BurstLoss   float64 // Target steady-state loss rate (e.g. 0.10)
	MeanBurst   float64 // Mean consecutive dropped packets (e.g. 3.5 for 3-4 pkt bursts)
	RevLossRate float64 // Reverse-channel packet loss rate

	// Scenario 5: Congestion spike (initial random loss so FEC engages, followed by +60ms queue ramp + 8% loss).
	CongestionSpike      bool
	PreSpikeDuration     time.Duration
	PreSpikeLoss         float64
	QueueRampDuration    time.Duration
	MaxQueueDelay        time.Duration
	CongestionDropRate   float64
}

type udpChannelEmulator struct {
	profile channelProfile
	fwdConn *net.UDPConn
	revConn *net.UDPConn

	rxAddr *net.UDPAddr
	txAddr *net.UDPAddr

	startTime time.Time

	fwdTotalData   atomic.Uint64
	fwdDroppedData atomic.Uint64

	stopCh chan struct{}
	closed atomic.Bool
	wg     sync.WaitGroup
}

func newUDPChannelEmulator(profile channelProfile, rxAddr *net.UDPAddr) (*udpChannelEmulator, error) {
	fwdConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		return nil, err
	}
	revConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		_ = fwdConn.Close()
		return nil, err
	}
	_ = fwdConn.SetReadBuffer(2 << 20)
	_ = fwdConn.SetWriteBuffer(2 << 20)
	_ = revConn.SetReadBuffer(2 << 20)
	_ = revConn.SetWriteBuffer(2 << 20)

	return &udpChannelEmulator{
		profile: profile,
		fwdConn: fwdConn,
		revConn: revConn,
		rxAddr:  rxAddr,
		stopCh:  make(chan struct{}),
	}, nil
}

func (e *udpChannelEmulator) ForwardIngressAddr() *net.UDPAddr {
	return e.fwdConn.LocalAddr().(*net.UDPAddr)
}

func (e *udpChannelEmulator) ReverseIngressAddr() *net.UDPAddr {
	return e.revConn.LocalAddr().(*net.UDPAddr)
}

func (e *udpChannelEmulator) Start(txAddr *net.UDPAddr, seed int64, rawMode bool) {
	e.txAddr = txAddr
	e.startTime = time.Now()
	e.wg.Add(2)
	go e.forwardLoop(seed, rawMode)
	go e.reverseLoop(seed + 99991)
}

func (e *udpChannelEmulator) forwardLoop(seed int64, rawMode bool) {
	defer e.wg.Done()
	rng := rand.New(rand.NewSource(seed))
	buf := make([]byte, 2048)

	// Gilbert-Elliott 2-state burst state (Good -> Bad transitions drop a 3-4 packet burst).
	burstRem := 0
	pGB := 0.0
	if e.profile.Bursty && e.profile.MeanBurst > 0 && e.profile.BurstLoss > 0 && e.profile.BurstLoss < 1 {
		// Steady-state loss = MeanBurst / (MeanBurst + 1/pGB) => pGB = BurstLoss / ((1-BurstLoss) * MeanBurst)
		pGB = e.profile.BurstLoss / ((1.0 - e.profile.BurstLoss) * e.profile.MeanBurst)
	}

	baseOWD := e.profile.RTT / 2

	for {
		n, _, err := e.fwdConn.ReadFromUDP(buf)
		if err != nil {
			if e.closed.Load() {
				return
			}
			continue
		}
		now := time.Now()
		elapsed := now.Sub(e.startTime)

		// Determine if this datagram is an original data packet for accurate before-loss stats.
		isData := rawMode
		if !rawMode && n >= relay.HeaderSize {
			if hdr, perr := relay.UnmarshalHeader(buf[:n]); perr == nil && hdr.Type == relay.TypeData {
				isData = true
			}
		}
		if isData {
			e.fwdTotalData.Add(1)
		}

		// Evaluate drop decision.
		drop := false
		switch {
		case e.profile.CongestionSpike:
			if elapsed < e.profile.PreSpikeDuration {
				drop = rng.Float64() < e.profile.PreSpikeLoss
			} else {
				drop = rng.Float64() < e.profile.CongestionDropRate
			}
		case e.profile.Bursty:
			if burstRem > 0 {
				drop = true
				burstRem--
			} else if rng.Float64() < pGB {
				// Enter Bad state: drop a 3-4 packet burst (mean 3.5).
				drop = true
				burstRem = 2 + rng.Intn(2) // current packet + 2 or 3 more = 3 or 4 total
			}
		default:
			if e.profile.RandomLoss > 0 {
				drop = rng.Float64() < e.profile.RandomLoss
			}
		}

		if drop {
			if isData {
				e.fwdDroppedData.Add(1)
			}
			continue
		}

		// Compute forward one-way delay = propagation + queuing ramp + jitter.
		delay := baseOWD
		if e.profile.CongestionSpike && elapsed >= e.profile.PreSpikeDuration {
			into := elapsed - e.profile.PreSpikeDuration
			if into >= e.profile.QueueRampDuration {
				delay += e.profile.MaxQueueDelay
			} else if e.profile.QueueRampDuration > 0 {
				frac := float64(into) / float64(e.profile.QueueRampDuration)
				delay += time.Duration(frac * float64(e.profile.MaxQueueDelay))
			}
		}
		if e.profile.Jitter > 0 {
			delay += time.Duration(rng.Int63n(int64(e.profile.Jitter)))
		}

		pkt := make([]byte, n)
		copy(pkt, buf[:n])
		if delay <= 0 {
			_, _ = e.revConn.WriteToUDP(pkt, e.rxAddr)
		} else {
			time.AfterFunc(delay, func() {
				select {
				case <-e.stopCh:
					return
				default:
					_, _ = e.revConn.WriteToUDP(pkt, e.rxAddr)
				}
			})
		}
	}
}

func (e *udpChannelEmulator) reverseLoop(seed int64) {
	defer e.wg.Done()
	rng := rand.New(rand.NewSource(seed))
	buf := make([]byte, 2048)
	baseOWD := e.profile.RTT / 2

	for {
		n, _, err := e.revConn.ReadFromUDP(buf)
		if err != nil {
			if e.closed.Load() {
				return
			}
			continue
		}
		if e.profile.RevLossRate > 0 && rng.Float64() < e.profile.RevLossRate {
			continue
		}
		delay := baseOWD
		if e.profile.Jitter > 0 {
			delay += time.Duration(rng.Int63n(int64(e.profile.Jitter)))
		}
		pkt := make([]byte, n)
		copy(pkt, buf[:n])
		if delay <= 0 {
			_, _ = e.fwdConn.WriteToUDP(pkt, e.txAddr)
		} else {
			time.AfterFunc(delay, func() {
				select {
				case <-e.stopCh:
					return
				default:
					_, _ = e.fwdConn.WriteToUDP(pkt, e.txAddr)
				}
			})
		}
	}
}

func (e *udpChannelEmulator) Close() {
	if e.closed.Swap(true) {
		return
	}
	close(e.stopCh)
	_ = e.fwdConn.Close()
	_ = e.revConn.Close()
	e.wg.Wait()
}

// ---------------------------------------------------------------------------
// Realistic 60fps Multi-Packet HEVC Stream Generator & Benchmark Runner
// ---------------------------------------------------------------------------

type simPacket struct {
	pktID      uint32
	frameID    uint32
	pktInFrame uint16
	framePkts  uint16
	frameEnd   bool
	payload    []byte
}

func generateHEVCStream(duration time.Duration, fps int, seed int64) (frames int, packets []simPacket, totalBytes uint64) {
	rng := rand.New(rand.NewSource(seed))
	frames = int(duration.Seconds() * float64(fps))
	if frames < 1 {
		frames = 1
	}

	// ~18 Mbps at 60fps: ~28 packets/frame (25-31 pkt variance), variable sizes 900-1350B
	// (~1265B avg -> 28 * 1265 * 8 * 60 = 17.0 Mbps; with I-frame spikes ~17.5 Mbps).
	packets = make([]simPacket, 0, frames*29)
	var pktID uint32 = 1
	const ssrc uint32 = 0x53525450

	for f := 0; f < frames; f++ {
		framePkts := 25 + rng.Intn(7) // 25..31 packets/frame (~28 avg)
		rtpTS := uint32(f) * 1500     // 90kHz / 60fps = 1500 ticks per frame
		for p := 0; p < framePkts; p++ {
			frameEnd := p == framePkts-1
			var sz int
			if frameEnd {
				// Realistic smaller tail slice: 900..1150B
				sz = 900 + rng.Intn(251)
			} else {
				// Realistic HEVC FU-A slices: 1150..1350B
				sz = 1150 + rng.Intn(201)
			}
			buf := make([]byte, sz)
			// Realistic 12-byte unencrypted RTP header (just like SRTP RFC 3711).
			buf[0] = 0x80 // V=2
			buf[1] = 100  // HEVC payload type (matches internal/rfb/media/reply.go:15)
			if frameEnd {
				buf[1] |= 0x80 // RTP Marker bit
			}
			binary.BigEndian.PutUint16(buf[2:4], uint16(pktID))
			binary.BigEndian.PutUint32(buf[4:8], rtpTS)
			binary.BigEndian.PutUint32(buf[8:12], ssrc)

			// Embed synthetic packet metadata + deterministic encrypted-looking SRTP bytes + 10B auth tag.
			binary.BigEndian.PutUint32(buf[12:16], pktID)
			binary.BigEndian.PutUint32(buf[16:20], uint32(f))
			binary.BigEndian.PutUint16(buf[20:22], uint16(p))
			binary.BigEndian.PutUint16(buf[22:24], uint16(framePkts))
			rng.Read(buf[24:])

			packets = append(packets, simPacket{
				pktID:      pktID,
				frameID:    uint32(f),
				pktInFrame: uint16(p),
				framePkts:  uint16(framePkts),
				frameEnd:   frameEnd,
				payload:    buf,
			})
			totalBytes += uint64(sz)
			pktID++
		}
	}
	return frames, packets, totalBytes
}

type benchResult struct {
	Scenario         string
	Mode             relay.RelayMode
	TotalFrames      int
	CompletedFrames  int
	FrameCompPct     float64
	LossBeforePct    float64
	LossAfterPct     float64
	FECRecovered     uint64
	RTXRecovered     uint64
	SRTPDupLeaks     uint64
	ByteMismatches   uint64
	P50RecoveryMS    float64
	P99RecoveryMS    float64
	HasRecoveryLat   bool
	OverheadPct      float64
	RCTLAction       string
	PeakM            int
	FinalM           int
	CongestionEvents uint64
}

func runSingleBench(profile channelProfile, mode relay.RelayMode, frames int, packets []simPacket, fps int, seed int64) (benchResult, error) {
	expectedByID := make(map[uint32][]byte, len(packets))
	frameExpectedPkts := make([]int, frames)
	for _, p := range packets {
		expectedByID[p.pktID] = p.payload
		frameExpectedPkts[p.frameID] = int(p.framePkts)
	}

	var mu sync.Mutex
	seenPktID := make(map[uint32]struct{}, len(packets))
	frameRecvPkts := make([]int, frames)
	var dupLeaks atomic.Uint64
	var byteMismatches atomic.Uint64

	rx, err := relay.NewReceiverRelay(relay.ReceiverConfig{
		SessionID: 0x05510527,
		Mode:      mode,
		OnDeliver: func(legID relay.LegID, seq uint32, payload []byte, meta relay.DeliveryMeta) {
			if len(payload) < 24 {
				byteMismatches.Add(1)
				return
			}
			pktID := binary.BigEndian.Uint32(payload[12:16])
			frameID := binary.BigEndian.Uint32(payload[16:20])

			orig, ok := expectedByID[pktID]
			if !ok || !bytes.Equal(orig, payload) {
				byteMismatches.Add(1)
				return
			}

			mu.Lock()
			if _, dup := seenPktID[pktID]; dup {
				dupLeaks.Add(1)
			} else {
				seenPktID[pktID] = struct{}{}
				if int(frameID) < len(frameRecvPkts) {
					frameRecvPkts[frameID]++
				}
			}
			mu.Unlock()
		},
	})
	if err != nil {
		return benchResult{}, err
	}
	defer rx.Close()

	emu, err := newUDPChannelEmulator(profile, rx.LocalAddr())
	if err != nil {
		return benchResult{}, err
	}
	defer emu.Close()

	// Point ReceiverRelay reverse channel through the emulator.
	rx2Addr := emu.ReverseIngressAddr()
	// Re-create rx with SenderAddr configured so NACK/Pong/Telemetry traverse the emulator cleanly.
	_ = rx.Close()
	rx, err = relay.NewReceiverRelay(relay.ReceiverConfig{
		SessionID:  0x05510527,
		Mode:       mode,
		SenderAddr: rx2Addr,
		OnDeliver: func(legID relay.LegID, seq uint32, payload []byte, meta relay.DeliveryMeta) {
			if len(payload) < 24 {
				byteMismatches.Add(1)
				return
			}
			pktID := binary.BigEndian.Uint32(payload[12:16])
			frameID := binary.BigEndian.Uint32(payload[16:20])

			orig, ok := expectedByID[pktID]
			if !ok || !bytes.Equal(orig, payload) {
				byteMismatches.Add(1)
				return
			}

			mu.Lock()
			if _, dup := seenPktID[pktID]; dup {
				dupLeaks.Add(1)
			} else {
				seenPktID[pktID] = struct{}{}
				if int(frameID) < len(frameRecvPkts) {
					frameRecvPkts[frameID]++
				}
			}
			mu.Unlock()
		},
	})
	if err != nil {
		return benchResult{}, err
	}
	defer rx.Close()
	emu.rxAddr = rx.LocalAddr()

	tx, err := relay.NewSenderRelay(relay.SenderConfig{
		SessionID:  0x05510527,
		Mode:       mode,
		RemoteAddr: emu.ForwardIngressAddr(),
		NominalK:   8,
		MaxM:       4,
	})
	if err != nil {
		return benchResult{}, err
	}
	defer tx.Close()

	emu.Start(tx.LocalAddr(), seed, mode == relay.ModeRaw)

	// Allow initial Ping/Pong RTT measurement (~25ms) before streaming frames.
	if mode != relay.ModeRaw {
		time.Sleep(30 * time.Millisecond)
	}

	// Stream frames at 60fps (16.667ms per frame), pacing packets across ~6ms per frame
	// just like screensharingd's HEVC encoder bursts.
	framePeriod := time.Second / time.Duration(fps)
	streamStart := time.Now()
	idx := 0
	for f := 0; f < frames; f++ {
		targetFrameStart := streamStart.Add(time.Duration(f) * framePeriod)
		if wait := time.Until(targetFrameStart); wait > 0 {
			time.Sleep(wait)
		}
		fPkts := frameExpectedPkts[f]
		pktSpacing := (6 * time.Millisecond) / time.Duration(max(1, fPkts))
		for p := 0; p < fPkts && idx < len(packets); p++ {
			sp := packets[idx]
			idx++
			if err := tx.Send(relay.LegVideo1, sp.payload, sp.frameEnd); err != nil {
				return benchResult{}, err
			}
			if p < fPkts-1 {
				time.Sleep(pktSpacing)
			}
		}
	}
	tx.FlushAll()

	// Drain in-flight FEC parity shards and final RTX rounds (longer under +60ms congestion queue).
	drainTime := 200 * time.Millisecond
	if profile.CongestionSpike {
		drainTime = 320 * time.Millisecond
	}
	time.Sleep(drainTime)
	rx.Drain()

	txM := tx.Metrics()
	rxM := rx.Metrics()

	mu.Lock()
	deliveredCount := len(seenPktID)
	completedFrames := 0
	for f := 0; f < frames; f++ {
		if frameRecvPkts[f] == frameExpectedPkts[f] {
			completedFrames++
		}
	}
	mu.Unlock()

	totalSent := float64(len(packets))
	fwdTotal := emu.fwdTotalData.Load()
	fwdDropped := emu.fwdDroppedData.Load()
	lossBefore := 0.0
	if fwdTotal > 0 {
		lossBefore = (float64(fwdDropped) / float64(fwdTotal)) * 100.0
	}
	lossAfter := ((totalSent - float64(deliveredCount)) / totalSent) * 100.0
	if lossAfter < 0 {
		lossAfter = 0
	}

	action := "—"
	switch mode {
	case relay.ModeRaw:
		action = "None (Raw UDP)"
	case relay.ModePhase1RTX:
		if rxM.RCTL.Logical.CongestionSignal == relay.CongestionActive || rxM.CongestionEvents > 0 {
			action = fmt.Sprintf("RTX-only + RCTL Cong (OWRD %.0fms)", float64(rxM.RCTL.Logical.CleanOWRD.Microseconds())/1000.0)
		} else {
			action = "RTX-only (m=0)"
		}
	case relay.ModePhase2FECRTX:
		if txM.RCTL.FECBackoffCount > 0 || txM.CongestionEvents > 0 || rxM.CongestionEvents > 0 {
			action = fmt.Sprintf("BACKOFF m:%d->%d + RCTL(x%.2f)", txM.PeakM, txM.CurrentM, rxM.RCTL.Logical.RecommendedBitrateScale)
		} else if txM.PeakM == 0 {
			action = "Clean LAN (8+0)"
		} else {
			action = fmt.Sprintf("Dynamic 8+%d (%s)", txM.CurrentM, shortAction(txM.RCTL.Action))
		}
	}

	return benchResult{
		Scenario:         profile.Name,
		Mode:             mode,
		TotalFrames:      frames,
		CompletedFrames:  completedFrames,
		FrameCompPct:     (float64(completedFrames) / float64(frames)) * 100.0,
		LossBeforePct:    lossBefore,
		LossAfterPct:     lossAfter,
		FECRecovered:     rxM.FECRecovered,
		RTXRecovered:     rxM.RTXRecovered,
		SRTPDupLeaks:     dupLeaks.Load(),
		ByteMismatches:   byteMismatches.Load(),
		P50RecoveryMS:    float64(rxM.P50RecoveryLatency.Microseconds()) / 1000.0,
		P99RecoveryMS:    float64(rxM.P99RecoveryLatency.Microseconds()) / 1000.0,
		HasRecoveryLat:   len(rxM.RecoveryLatencySamples) > 0,
		OverheadPct:      txM.OverheadPct,
		RCTLAction:       action,
		PeakM:            txM.PeakM,
		FinalM:           txM.CurrentM,
		CongestionEvents: max(txM.CongestionEvents, rxM.CongestionEvents),
	}, nil
}

func shortAction(a string) string {
	switch a {
	case "FEC_RAMP_RANDOM_LOSS":
		return "RandomLoss"
	case "FEC_RAMP_BURST_LOSS":
		return "BurstLoss"
	case "FEC_BACKOFF_SIGNAL_RCTL":
		return "Backoff+RCTL"
	case "FEC_SHED_ELEVATED_QUEUE":
		return "ShedQueue"
	case "PASS_CLEAN_LAN":
		return "CleanLAN"
	default:
		return a
	}
}

func runBenchmark(duration time.Duration) error {
	const fps = 60
	frames, packets, totalBytes := generateHEVCStream(duration, fps, 20250401)
	mbps := (float64(totalBytes) * 8.0) / duration.Seconds() / 1e6

	fmt.Printf("OpenScreenSharing Plan A (Phase 1 + Phase 2) Real-UDP Loopback Benchmark\n")
	fmt.Printf("Stream: %d fps HEVC | %d frames (%v) | %d packets (%.1f pkts/frame, 900-1350B) | %.2f Mbps\n\n",
		fps, frames, duration, len(packets), float64(len(packets))/float64(frames), mbps)

	scenarios := []channelProfile{
		{
			Name:       "1. Clean LAN (0% loss, 8ms RTT)",
			RTT:        8 * time.Millisecond,
			Jitter:     500 * time.Microsecond,
			RandomLoss: 0.0,
		},
		{
			Name:        "2. 5% Random Loss (15ms RTT, 3ms jit)",
			RTT:         15 * time.Millisecond,
			Jitter:      3 * time.Millisecond,
			RandomLoss:  0.05,
			RevLossRate: 0.02,
		},
		{
			Name:        "3. 10% Random Loss (15ms RTT, 4ms jit)",
			RTT:         15 * time.Millisecond,
			Jitter:      4 * time.Millisecond,
			RandomLoss:  0.10,
			RevLossRate: 0.04,
		},
		{
			Name:        "4. 10% Bursty 3-4pkts (15ms RTT, 4ms jit)",
			RTT:         15 * time.Millisecond,
			Jitter:      4 * time.Millisecond,
			Bursty:      true,
			BurstLoss:   0.10,
			MeanBurst:   3.5,
			RevLossRate: 0.04,
		},
		{
			Name:               "5. Congestion Spike (+60ms Q + 8% loss)",
			RTT:                15 * time.Millisecond,
			Jitter:             2 * time.Millisecond,
			RevLossRate:        0.02,
			CongestionSpike:    true,
			PreSpikeDuration:   600 * time.Millisecond,
			PreSpikeLoss:       0.04,
			QueueRampDuration:  400 * time.Millisecond,
			MaxQueueDelay:      60 * time.Millisecond,
			CongestionDropRate: 0.08,
		},
	}

	modes := []relay.RelayMode{
		relay.ModeRaw,
		relay.ModePhase1RTX,
		relay.ModePhase2FECRTX,
	}

	results := make([]benchResult, 0, len(scenarios)*len(modes))
	for si, sc := range scenarios {
		for _, mode := range modes {
			res, err := runSingleBench(sc, mode, frames, packets, fps, int64(10000+si*100))
			if err != nil {
				return fmt.Errorf("scenario %q mode %s: %w", sc.Name, mode, err)
			}
			results = append(results, res)
		}
	}

	// Print clean Markdown benchmark table.
	fmt.Println("| Scenario | Mode | Frame Completion % | Packet Loss (Before -> After) | FEC / RTX Rec | SRTP Dup Leaks | P50 / P99 Rec Lat (ms) | BW Overhead % | RCTL Congestion Action |")
	fmt.Println("| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |")

	var totalDups, totalMismatches uint64
	var congVerified bool

	for _, r := range results {
		totalDups += r.SRTPDupLeaks
		totalMismatches += r.ByteMismatches
		if strings.HasPrefix(r.Scenario, "5.") && r.Mode == relay.ModePhase2FECRTX {
			if r.PeakM > 0 && r.FinalM == 0 && r.CongestionEvents > 0 {
				congVerified = true
			}
		}

		latStr := "—"
		if r.HasRecoveryLat {
			latStr = fmt.Sprintf("%.2f / %.2f", r.P50RecoveryMS, r.P99RecoveryMS)
		}
		recStr := "—"
		if r.Mode != relay.ModeRaw {
			recStr = fmt.Sprintf("%d / %d", r.FECRecovered, r.RTXRecovered)
		}

		fmt.Printf("| %s | %s | **%.2f%%** (%d/%d) | %.2f%% -> **%.2f%%** | %s | %d | %s | %.1f%% | %s |\n",
			r.Scenario,
			r.Mode.String(),
			r.FrameCompPct, r.CompletedFrames, r.TotalFrames,
			r.LossBeforePct, r.LossAfterPct,
			recStr,
			r.SRTPDupLeaks,
			latStr,
			r.OverheadPct,
			r.RCTLAction,
		)
	}

	fmt.Println()
	fmt.Printf("Integrity Verification: ByteMismatches=%d | SRTPDuplicateLeaks=%d | Scenario5_FECBackoffAndRCTLSignal=%v\n",
		totalMismatches, totalDups, congVerified)

	if totalMismatches > 0 {
		return fmt.Errorf("bit-for-bit integrity check failed: %d byte mismatches", totalMismatches)
	}
	if totalDups > 0 {
		return fmt.Errorf("SRTP duplicate leak invariant violated: %d duplicates", totalDups)
	}
	if !congVerified {
		return fmt.Errorf("Scenario 5 failed to verify FEC backoff and RCTL congestion signal")
	}
	return nil
}

// ---------------------------------------------------------------------------
// Live Two-Process Daemon Skeleton (--server / --client)
// ---------------------------------------------------------------------------

func runServer(controlAddr, udpAddr, upstreamUDP string, psk []byte, defaultMode relay.RelayMode) error {
	var (
		mu       sync.Mutex
		activeTx *relay.SenderRelay
	)

	srv, err := relay.NewControlServer(controlAddr, psk, func(req relay.AnnounceRequest, remote net.Addr) (relay.AnnounceResponse, error) {
		fmt.Printf("[server] Authenticated control handshake from %s | session=0x%08x mode=%s token=%q\n",
			remote, req.SessionID, req.Mode, req.SessionToken)
		fmt.Printf("[server] Announced Apple Ports (zero SRTP keys / zero RFB creds): Video1=%d(en=%v,hdr=%v) Video2=%d(en=%v) Audio=%d(en=%v)\n",
			req.Ports.Video.Port, req.Ports.Video.Enabled, req.Ports.Video.HDR,
			req.Ports.Video2.Port, req.Ports.Video2.Enabled,
			req.Ports.Audio.Port, req.Ports.Audio.Enabled)

		var clientUDP *net.UDPAddr
		if req.ClientUDPAddr != "" {
			var rerr error
			clientUDP, rerr = net.ResolveUDPAddr("udp", req.ClientUDPAddr)
			if rerr != nil {
				return relay.AnnounceResponse{}, fmt.Errorf("invalid client_udp_addr: %w", rerr)
			}
		}

		mode := req.Mode
		if mode > relay.ModePhase2FECRTX {
			mode = defaultMode
		}

		mu.Lock()
		if activeTx != nil {
			_ = activeTx.Close()
			activeTx = nil
		}
		tx, err := relay.NewSenderRelay(relay.SenderConfig{
			SessionID:  req.SessionID,
			Mode:       mode,
			ListenAddr: udpAddr,
			RemoteAddr: clientUDP,
			NominalK:   8,
			MaxM:       4,
		})
		if err != nil {
			mu.Unlock()
			return relay.AnnounceResponse{}, err
		}
		inAddr, err := tx.StartIngressUDP(relay.LegVideo1, upstreamUDP)
		if err != nil {
			_ = tx.Close()
			mu.Unlock()
			return relay.AnnounceResponse{}, err
		}
		activeTx = tx
		mu.Unlock()

		fmt.Printf("[server] SenderRelay active: ingress=%s -> outerUDP=%s -> client=%v\n",
			inAddr, tx.LocalAddr(), clientUDP)

		return relay.AnnounceResponse{
			Accepted:     true,
			SessionID:    req.SessionID,
			RelayUDPPort: uint16(tx.LocalAddr().Port),
			Mode:         mode,
		}, nil
	})
	if err != nil {
		return err
	}
	defer func() {
		_ = srv.Close()
		mu.Lock()
		if activeTx != nil {
			_ = activeTx.Close()
		}
		mu.Unlock()
	}()

	fmt.Printf("[server] Listening on control TCP %s (default mode=%s). Waiting for authenticated client...\n", srv.Addr(), defaultMode)
	go func() {
		if err := srv.Serve(); err != nil {
			fmt.Fprintf(os.Stderr, "[server] control serve error: %v\n", err)
		}
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-sigCh:
			fmt.Println("\n[server] Shutting down.")
			return nil
		case <-ticker.C:
			mu.Lock()
			tx := activeTx
			mu.Unlock()
			if tx != nil {
				m := tx.Metrics()
				fmt.Printf("[server] sent=%d parity=%d rtx=%d nacks=%d overhead=%.1f%% fec=8+%d congEvents=%d action=%s\n",
					m.Sent, m.ParitySent, m.RTXSent, m.NACKsReceived, m.OverheadPct, m.CurrentM, m.CongestionEvents, m.RCTL.Action)
			}
		}
	}
}

func runClient(controlAddr, udpAddr, downstreamUDP string, psk []byte, mode relay.RelayMode, videoPort, audioPort uint16) error {
	var fwdAddr *net.UDPAddr
	if downstreamUDP != "" {
		var err error
		fwdAddr, err = net.ResolveUDPAddr("udp", downstreamUDP)
		if err != nil {
			return fmt.Errorf("invalid downstream-udp: %w", err)
		}
	}

	sessionID := uint32(0x05520251)
	rx, err := relay.NewReceiverRelay(relay.ReceiverConfig{
		SessionID:     sessionID,
		Mode:          mode,
		ListenAddr:    udpAddr,
		ForwardToAddr: fwdAddr,
	})
	if err != nil {
		return err
	}
	defer rx.Close()

	cli, err := relay.NewControlClient(psk)
	if err != nil {
		return err
	}

	decodedPorts := &media.Ports{
		Video: media.Leg{Port: videoPort, Enabled: true, HDR: true},
		Audio: media.Leg{Port: audioPort, Enabled: audioPort > 0},
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	resp, err := cli.Announce(ctx, controlAddr, relay.AnnounceRequest{
		SessionToken:  fmt.Sprintf("oss-session-%d", time.Now().Unix()),
		SessionID:     sessionID,
		Mode:          mode,
		Ports:         relay.RelayPortsFromMedia(decodedPorts),
		ClientUDPAddr: rx.LocalAddr().String(),
	})
	if err != nil {
		return fmt.Errorf("control announce failed: %w", err)
	}
	fmt.Printf("[client] Mutual PSK auth succeeded! session=0x%08x mode=%s relayUDPPort=%d localUDP=%s\n",
		resp.SessionID, resp.Mode, resp.RelayUDPPort, rx.LocalAddr())
	if fwdAddr != nil {
		fmt.Printf("[client] Forwarding bit-for-bit opaque SRTP payloads to %s\n", fwdAddr)
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-sigCh:
			fmt.Println("\n[client] Shutting down.")
			return nil
		case <-ticker.C:
			m := rx.Metrics()
			fmt.Printf("[client] delivered=%d (orig=%d fec=%d rtx=%d) dupBlocked=%d unrec=%d cleanOWRD=%.2fms cong=%s\n",
				m.Delivered, m.DeliveredOriginal, m.FECRecovered, m.RTXRecovered, m.DuplicatesBlocked, m.Unrecovered,
				float64(m.RCTL.Logical.CleanOWRD.Microseconds())/1000.0, m.RCTL.Logical.CongestionSignal)
		}
	}
}
