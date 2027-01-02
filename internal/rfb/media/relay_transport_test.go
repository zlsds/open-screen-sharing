package media

import (
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/hex"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

func buildPortsReply(audioPort uint16, audioEnabled bool, videoPort uint16, videoHDR bool, video2Port uint16, video2Enabled bool) []byte {
	body := make([]byte, 26)
	binary.BigEndian.PutUint16(body[0:2], 1) // ports reply
	writeLeg := func(off int, port uint16, enabled, hdr bool) {
		binary.BigEndian.PutUint16(body[off:off+2], port)
		var flags uint32
		if enabled {
			flags |= 1
		}
		if hdr {
			flags |= 2
		}
		binary.BigEndian.PutUint32(body[off+2:off+6], flags)
	}
	writeLeg(8, audioPort, audioEnabled, false)
	writeLeg(14, videoPort, true, videoHDR)
	writeLeg(20, video2Port, video2Enabled, false)

	payload := make([]byte, 2+len(body))
	binary.BigEndian.PutUint16(payload[0:2], uint16(len(body)))
	copy(payload[2:], body)
	return payload
}

type testSRTPProtector struct {
	keys        *sessionKeys
	derivedSalt [aes.BlockSize]byte
}

func newTestSRTPProtector(t *testing.T, masterKey []byte) *testSRTPProtector {
	t.Helper()
	keys := deriveSessionKeys(masterKey, 0)
	masterCipher, err := aes.NewCipher(masterKey[:32])
	if err != nil {
		t.Fatal(err)
	}
	var salt [aes.BlockSize]byte
	copy(salt[:], masterKey[32:])
	salt[7] ^= 2
	var derivedSalt [aes.BlockSize]byte
	cipher.NewCTR(masterCipher, salt[:]).XORKeyStream(derivedSalt[:sessionSaltLength], derivedSalt[:sessionSaltLength])
	return &testSRTPProtector{keys: keys, derivedSalt: derivedSalt}
}

func (p *testSRTPProtector) protect(ssrc uint32, index uint64, timestamp uint32, pt byte, marker bool, payload []byte) []byte {
	pkt := make([]byte, 12+len(payload))
	pkt[0] = 0x80
	pkt[1] = pt & 0x7f
	if marker {
		pkt[1] |= 0x80
	}
	binary.BigEndian.PutUint16(pkt[2:4], uint16(index))
	binary.BigEndian.PutUint32(pkt[4:8], timestamp)
	binary.BigEndian.PutUint32(pkt[8:12], ssrc)
	copy(pkt[12:], payload)

	iv := p.derivedSalt
	var counter [aes.BlockSize]byte
	binary.BigEndian.PutUint32(counter[4:8], ssrc)
	binary.BigEndian.PutUint64(counter[8:], index<<16)
	for i := range iv {
		iv[i] ^= counter[i]
	}
	cipher.NewCTR(p.keys.block, iv[:]).XORKeyStream(pkt[12:], pkt[12:])
	return append(pkt, p.keys.rtpTag(pkt, uint32(index>>16))...)
}

type noopSink struct {
	stopped chan error
}

func (s noopSink) VideoFormat(VideoFormat)         {}
func (s noopSink) VideoAccessUnit(VideoAccessUnit) {}
func (s noopSink) AudioFormat(AudioFormat)         {}
func (s noopSink) AudioPacket(AudioPacket)         {}
func (s noopSink) StreamStopped(err error) {
	if s.stopped != nil {
		select {
		case s.stopped <- err:
		default:
		}
	}
}

// Test 1: recovered == true packets in rateFeedback & receptionStats clear loss gaps
// without spiking owrdEstimator or RFC 3550 r.jitter, and physical congestion floor
// surfaces into RCTL feedback cleanly.
func TestDualLayerRCTLRecoveredPacketIsolation(t *testing.T) {
	epoch := time.Unix(1000, 0)
	const ssrc uint32 = 0x11223344

	t.Run("recovered packets clear gaps without spiking OWRD or jitter", func(t *testing.T) {
		feedback := newRateFeedback(epoch)
		feedback.videoArrived = true
		var stats receptionStats

		// Baseline: clean packets spaced 16ms apart (384 ticks @ 24kHz videoClockRate) with zero queuing delay.
		const stepMS = 16
		const stepTicks = stepMS * videoClockRate / 1000
		now := epoch
		for i := uint16(1); i <= 40; i++ {
			ts := uint32(i) * stepTicks
			if i == 20 || i == 21 {
				// Simulate 2 lost packets that will arrive late via FEC/RTX recovery.
				now = now.Add(stepMS * time.Millisecond)
				continue
			}
			stats.recordWithRecovery(i, ts, videoClockRate, now, false)
			feedback.recordWithRecovery(ssrc, i, ts, now, false)
			now = now.Add(stepMS * time.Millisecond)
		}

		owrdBefore := feedback.delay.value
		jitterBefore := stats.jitter
		if owrdBefore > 0.002 {
			t.Fatalf("clean baseline OWRD unexpectedly high: %v s", owrdBefore)
		}
		if jitterBefore > 1.0 {
			t.Fatalf("clean baseline jitter unexpectedly high: %v", jitterBefore)
		}

		// Deliver the 2 missing packets 80ms late as FEC/RTX-recovered packets!
		lateArrival := now.Add(80 * time.Millisecond)
		for _, seq := range []uint16{20, 21} {
			ts := uint32(seq) * stepTicks
			stats.recordWithRecovery(seq, ts, videoClockRate, lateArrival, true)
			feedback.recordWithRecovery(ssrc, seq, ts, lateArrival, true)
		}

		// 1. Both packets must be counted in received and must NOT spike OWRD or jitter!
		if stats.received != 40 {
			t.Fatalf("stats.received = %d, want 40", stats.received)
		}
		if stats.highestSequence != 40 {
			t.Fatalf("stats.highestSequence = %d, want 40", stats.highestSequence)
		}
		if stats.jitter != jitterBefore {
			t.Fatalf("recovered packets mutated RFC 3550 jitter: before=%v after=%v", jitterBefore, stats.jitter)
		}
		if feedback.delay.value != owrdBefore {
			t.Fatalf("recovered packets mutated OWRD estimator: before=%v after=%v", owrdBefore, feedback.delay.value)
		}

		// 2. Loss gap in rateLossWindow must be cleared (RCTL burstLoss == 0).
		reportAt := now.Add(rateLossReorderGrace + 5*time.Millisecond)
		out, ok := feedback.appendReport(nil, 999, reportAt)
		if !ok {
			t.Fatal("expected RCTL report")
		}
		if burstLoss := binary.BigEndian.Uint16(out[28:]) >> 12; burstLoss != 0 {
			t.Fatalf("recovered packets failed to clear rateLossWindow gap: burstLoss = %d, want 0", burstLoss)
		}
	})

	t.Run("physical congestion floor surfaces into RCTL wire delay", func(t *testing.T) {
		feedback := newRateFeedback(epoch)
		feedback.videoArrived = true
		feedback.recordWithRecovery(ssrc, 1, 9000, epoch, false)
		feedback.recordWithRecovery(ssrc, 2, 10440, epoch.Add(16*time.Millisecond), false)

		feedback.setCongestionOWRDFloor(60 * time.Millisecond)
		out, ok := feedback.appendReport(nil, 999, epoch.Add(40*time.Millisecond))
		if !ok {
			t.Fatal("expected RCTL report")
		}
		packedDelay := binary.BigEndian.Uint16(out[26:])
		// 60ms * 8192 = 491.52 -> ~491
		if packedDelay < 450 {
			t.Fatalf("expected physical congestion floor to raise packed RCTL OWRD >= 450, got %d", packedDelay)
		}

		// Clearing congestion floor returns to clean OWRD.
		feedback.setCongestionOWRDFloor(0)
		out2, ok := feedback.appendReport(nil, 999, epoch.Add(60*time.Millisecond))
		if !ok {
			t.Fatal("expected second RCTL report")
		}
		if packedDelay2 := binary.BigEndian.Uint16(out2[26:]); packedDelay2 > 50 {
			t.Fatalf("expected cleared congestion floor to restore clean OWRD <= 50, got %d", packedDelay2)
		}
	})

	t.Run("mapRelayCongestionToRCTL maps Elevated and Active tiers accurately", func(t *testing.T) {
		floor, burst, active := mapRelayCongestionToRCTL(relay.CongestionNone, 5*time.Millisecond)
		if floor != 0 || burst != 0 || active {
			t.Fatalf("CongestionNone = (%v, %d, %v), want (0, 0, false)", floor, burst, active)
		}

		floor, burst, active = mapRelayCongestionToRCTL(relay.CongestionElevated, 18*time.Millisecond)
		if floor != relayElevatedMinFloor || burst != 1 || active {
			t.Fatalf("CongestionElevated(18ms) = (%v, %d, %v), want (%v, 1, false)", floor, burst, active, relayElevatedMinFloor)
		}

		floor, burst, active = mapRelayCongestionToRCTL(relay.CongestionActive, 55*time.Millisecond)
		if floor != 55*time.Millisecond || burst != 2 || !active {
			t.Fatalf("CongestionActive(55ms) = (%v, %d, %v), want (55ms, 2, true)", floor, burst, active)
		}

		floor, burst, active = mapRelayCongestionToRCTL(relay.CongestionActive, 90*time.Millisecond)
		if floor != 90*time.Millisecond || burst != 3 || !active {
			t.Fatalf("CongestionActive(90ms) = (%v, %d, %v), want (90ms, 3, true)", floor, burst, active)
		}
	})
}

// Test 2: Full media.Stream HandleRectangle(Ports) with RelayConfig.Enabled = true
// against a local relay.ControlServer + video/audio relay.SenderRelay verifying:
//   - Announce ACK precedes Offer (completes BEFORE HandleRectangle returns)
//   - Idempotent same-port resize keeps relay open (no second Announce)
//   - Bidirectional SRTP/SRTCP + FIR uplink (isFIR == true) work
//   - Recovered packets don't poison OWRD
//   - Stream.Close() tears down ControlServer bindings cleanly with -race
func TestStreamRelayEndToEndBidirectionalAndTeardown(t *testing.T) {
	// Test cross-format PSK compatibility: server gets 64-char hex bytes (like oss-relayd),
	// Stream gets 32-byte hex-decoded key (like libsharing).
	const pskHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	pskDecoded, err := hex.DecodeString(pskHex)
	if err != nil {
		t.Fatal(err)
	}

	var (
		announceCount atomic.Int32
		announced     atomic.Bool
		mu            sync.Mutex
		videoSender   *relay.SenderRelay
		audioSender   *relay.SenderRelay
		videoUplinks  = make(chan struct{ isRTCP, isFIR bool }, 32)
		audioUplinks  = make(chan struct{ isRTCP, isFIR bool }, 32)
	)

	ctrlSrv, err := relay.NewControlServer("127.0.0.1:0", []byte(pskHex), func(req relay.AnnounceRequest, remoteAddr net.Addr) (relay.AnnounceResponse, error) {
		announceCount.Add(1)

		var clientVideoAddr, clientAudioAddr *net.UDPAddr
		if req.ClientUDPAddr != "" {
			clientVideoAddr, _ = net.ResolveUDPAddr("udp", req.ClientUDPAddr)
		}
		if req.ClientAudioUDPAddr != "" {
			clientAudioAddr, _ = net.ResolveUDPAddr("udp", req.ClientAudioUDPAddr)
		}

		vSrv, err := relay.NewSenderRelay(relay.SenderConfig{
			SessionID:  req.SessionID,
			Mode:       req.Mode,
			ListenAddr: "127.0.0.1:0",
			RemoteAddr: clientVideoAddr,
			OnUplink: func(leg relay.LegID, payload []byte, isRTCP bool, isFIR bool) {
				select {
				case videoUplinks <- struct{ isRTCP, isFIR bool }{isRTCP: isRTCP, isFIR: isFIR}:
				default:
				}
			},
		})
		if err != nil {
			return relay.AnnounceResponse{}, err
		}

		var aSrv *relay.SenderRelay
		var audioPort uint16
		if req.Ports.Audio.Enabled {
			aSrv, err = relay.NewSenderRelay(relay.SenderConfig{
				SessionID:  req.SessionID,
				Mode:       req.Mode,
				ListenAddr: "127.0.0.1:0",
				RemoteAddr: clientAudioAddr,
				OnUplink: func(leg relay.LegID, payload []byte, isRTCP bool, isFIR bool) {
					select {
					case audioUplinks <- struct{ isRTCP, isFIR bool }{isRTCP: isRTCP, isFIR: isFIR}:
					default:
					}
				},
			})
			if err != nil {
				_ = vSrv.Close()
				return relay.AnnounceResponse{}, err
			}
			audioPort = uint16(aSrv.LocalAddr().Port)
		}

		mu.Lock()
		videoSender = vSrv
		audioSender = aSrv
		mu.Unlock()
		announced.Store(true)

		closer := io.Closer(funcCloser(func() error {
			if vSrv != nil {
				_ = vSrv.Close()
			}
			if aSrv != nil {
				_ = aSrv.Close()
			}
			return nil
		}))

		return relay.AnnounceResponse{
			Accepted:          true,
			SessionID:         req.SessionID,
			RelayUDPPort:      uint16(vSrv.LocalAddr().Port),
			RelayAudioUDPPort: audioPort,
			Mode:              req.Mode,
			BindingCloser:     closer,
		}, nil
	})
	if err != nil {
		t.Fatalf("NewControlServer: %v", err)
	}
	defer ctrlSrv.Close()
	go func() { _ = ctrlSrv.Serve() }()

	ctrlPort := ctrlSrv.Addr().(*net.TCPAddr).Port

	offer, err := NewOffer(OfferOptions{
		Codecs:           []Codec{CodecHEVC},
		TilesPerFrame:    1,
		Audio:            true,
		ImmediatePlayout: true,
	})
	if err != nil {
		t.Fatal(err)
	}

	sink := noopSink{stopped: make(chan error, 1)}
	stream := NewStream(StreamConfig{
		Offer:  offer,
		Remote: netip.MustParseAddr("127.0.0.1"),
		Local:  netip.MustParseAddr("127.0.0.1"),
		Sink:   sink,
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Relay: RelayConfig{
			Enabled:        true,
			ControlPort:    ctrlPort,
			VideoPort:      5903,
			AudioPort:      5904,
			PSK:            pskDecoded,
			Mode:           relay.ModePhase2FECRTX,
			ConnectTimeout: 500 * time.Millisecond,
		},
	})

	portsPayload := buildPortsReply(16400, true, 16402, false, 0, false)
	if err := stream.HandleRectangle(portsPayload); err != nil {
		t.Fatalf("HandleRectangle(Ports) failed: %v", err)
	}

	// 1. Announce ACK MUST have completed BEFORE HandleRectangle returned!
	if !announced.Load() {
		t.Fatal("Announce ACK did not complete before HandleRectangle(Ports) returned")
	}
	if !stream.Stats().RelayActive {
		t.Fatal("expected Stats().RelayActive == true")
	}

	// 2. Idempotent same-port resize MUST keep the relay open without re-announcing!
	if err := stream.HandleRectangle(portsPayload); err != nil {
		t.Fatalf("idempotent HandleRectangle(Ports) failed: %v", err)
	}
	if got := announceCount.Load(); got != 1 {
		t.Fatalf("expected announceCount == 1 after idempotent same-port resize, got %d", got)
	}

	mu.Lock()
	vSrv := videoSender
	aSrv := audioSender
	mu.Unlock()
	if vSrv == nil || aSrv == nil {
		t.Fatalf("expected both video and audio SenderRelays to be initialized")
	}

	// 3. Send SRTP video packets, SRTCP SR, and SRTP audio packets through SenderRelays.
	videoProt := newTestSRTPProtector(t, offer.videoReceive[:])
	audioProt := newTestSRTPProtector(t, offer.audioReceive[:])
	videoSRTCP := newSRTCPSender(offer.videoReceive[:])

	const videoSSRC uint32 = 0x22334455
	const audioSSRC uint32 = 0x66778899

	// Send 12 SRTP video packets + 1 SRTCP Sender Report.
	for seq := uint64(1); seq <= 12; seq++ {
		pkt := videoProt.protect(videoSSRC, seq, uint32(seq)*1440, payloadTypeHEVC, seq%4 == 0, []byte{0x40, 0x01, byte(seq), 0xaa})
		if err := vSrv.SendPacket(relay.LegVideo1, pkt, false, seq%4 == 0); err != nil {
			t.Fatalf("vSrv.SendPacket(%d): %v", seq, err)
		}
		time.Sleep(2 * time.Millisecond)
	}
	sr := make([]byte, 28)
	copy(sr, []byte{0x80, rtcpSenderReport, 0, 6})
	binary.BigEndian.PutUint32(sr[4:8], videoSSRC)
	if err := vSrv.SendPacket(relay.LegVideo1, videoSRTCP.appendProtected(nil, sr), true, false); err != nil {
		t.Fatalf("vSrv.SendPacket(SR): %v", err)
	}

	// Send 4 SRTP audio packets.
	for seq := uint64(1); seq <= 4; seq++ {
		apkt := audioProt.protect(audioSSRC, seq, uint32(seq)*960, payloadTypeAudio, false, []byte{0x01, 0x02, 0x03, byte(seq)})
		if err := aSrv.SendPacket(relay.LegAudio, apkt, false, false); err != nil {
			t.Fatalf("aSrv.SendPacket(%d): %v", seq, err)
		}
	}

	// 4. Trigger FIR uplink via RequestKeyframe() and verify isFIR == true reaches SenderRelay!
	stream.RequestKeyframe()

	deadline := time.Now().Add(2 * time.Second)
	var sawVideoRR, sawVideoFIR, sawAudioRR bool
	for time.Now().Before(deadline) {
		select {
		case u := <-videoUplinks:
			if u.isRTCP {
				sawVideoRR = true
			}
			if u.isFIR {
				sawVideoFIR = true
			}
		case u := <-audioUplinks:
			if u.isRTCP {
				sawAudioRR = true
			}
		default:
			st := stream.Stats()
			if st.VideoPackets >= 12 && st.SenderReports >= 1 && st.AudioBytes > 0 && sawVideoRR && sawVideoFIR && sawAudioRR {
				goto verified
			}
			time.Sleep(10 * time.Millisecond)
		}
	}

verified:
	st := stream.Stats()
	if st.VideoPackets < 12 {
		t.Fatalf("expected >= 12 VideoPackets via relay, got %d", st.VideoPackets)
	}
	if st.SenderReports < 1 {
		t.Fatalf("expected >= 1 SenderReports via relay, got %d", st.SenderReports)
	}
	if st.AudioBytes == 0 {
		t.Fatal("expected AudioBytes > 0 via audio relay")
	}
	if !sawVideoRR || !sawVideoFIR || !sawAudioRR {
		t.Fatalf("uplink check failed: videoRR=%v videoFIR=%v audioRR=%v", sawVideoRR, sawVideoFIR, sawAudioRR)
	}
	if vSrv.Metrics().FIRCancellations == 0 {
		t.Fatal("expected SenderRelay.FIRCancellations >= 1 on uplink FIR")
	}

	// 5. Verify Stream.Close() cleanly tears down ControlServer active session!
	if err := stream.Close(); err != nil {
		t.Fatalf("stream.Close(): %v", err)
	}
	closeDeadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(closeDeadline) {
		if _, _, active := ctrlSrv.ActiveSession(); !active {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("ControlServer active session was not torn down after Stream.Close()")
}

// Test 3: Unreachable relay control port cleanly falls back to direct dialLeg within ConnectTimeout.
func TestStreamRelayUnreachableFallbackToDirectUDP(t *testing.T) {
	// Allocate and immediately close a TCP port so dialing it fails fast with ECONNREFUSED.
	closedLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	closedPort := closedLn.Addr().(*net.TCPAddr).Port
	_ = closedLn.Close()

	// Pick an unused unprivileged UDP port for direct video leg fallback.
	probeUDP, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	directVideoPort := uint16(probeUDP.LocalAddr().(*net.UDPAddr).Port)
	_ = probeUDP.Close()

	offer, err := NewOffer(OfferOptions{
		Codecs:        []Codec{CodecHEVC},
		TilesPerFrame: 1,
		Audio:         false,
	})
	if err != nil {
		t.Fatal(err)
	}

	psk := make([]byte, 32)
	for i := range psk {
		psk[i] = byte(i + 1)
	}

	const timeout = 250 * time.Millisecond
	stream := NewStream(StreamConfig{
		Offer:  offer,
		Remote: netip.MustParseAddr("127.0.0.1"),
		Local:  netip.MustParseAddr("127.0.0.1"),
		Sink:   noopSink{stopped: make(chan error, 1)},
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Relay: RelayConfig{
			Enabled:        true,
			ControlPort:    closedPort,
			VideoPort:      5903,
			AudioPort:      5904,
			PSK:            psk,
			Mode:           relay.ModePhase2FECRTX,
			ConnectTimeout: timeout,
		},
	})
	defer stream.Close()

	t0 := time.Now()
	portsPayload := buildPortsReply(0, false, directVideoPort, false, 0, false)
	if err := stream.HandleRectangle(portsPayload); err != nil {
		t.Fatalf("HandleRectangle(Ports) should have fallen back to direct UDP, got error: %v", err)
	}
	elapsed := time.Since(t0)
	if elapsed > timeout+200*time.Millisecond {
		t.Fatalf("fallback took %v, expected within ConnectTimeout (%v)", elapsed, timeout)
	}

	st := stream.Stats()
	if st.RelayActive {
		t.Fatal("expected Stats().RelayActive == false after fallback to direct UDP")
	}
	if st.Ports.Video.Port != directVideoPort {
		t.Fatalf("expected direct video port %d, got %d", directVideoPort, st.Ports.Video.Port)
	}
}

// Test 4: End-to-end Plan A relay RS-FEC recovery while media.Stream decrypts
// delivered SRTP datagrams in-place. Verifies that ReceiverRelay isolates FEC
// group shard buffers from delivered payloads (zero data race, zero HMAC auth
// failures when RS-FEC reconstructs dropped encrypted SRTP packets).
func TestStreamRelayFECRecoveryWithInPlaceSRTPDecryption(t *testing.T) {
	const pskHex = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	pskDecoded, err := hex.DecodeString(pskHex)
	if err != nil {
		t.Fatal(err)
	}

	proxyConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer proxyConn.Close()

	var (
		mu          sync.Mutex
		videoSender *relay.SenderRelay
		droppedData atomic.Uint64
	)

	ctrlSrv, err := relay.NewControlServer("127.0.0.1:0", []byte(pskHex), func(req relay.AnnounceRequest, _ net.Addr) (relay.AnnounceResponse, error) {
		cAddr, err := net.ResolveUDPAddr("udp", req.ClientUDPAddr)
		if err != nil {
			return relay.AnnounceResponse{}, err
		}
		vSrv, err := relay.NewSenderRelay(relay.SenderConfig{
			SessionID:         req.SessionID,
			Mode:              relay.ModePhase2FECRTX,
			ListenAddr:        "127.0.0.1:0",
			RemoteAddr:        proxyConn.LocalAddr().(*net.UDPAddr),
			NominalK:          8,
			MaxM:              4,
			PartialFlushDelay: 50 * time.Millisecond,
		})
		if err != nil {
			return relay.AnnounceResponse{}, err
		}
		// Force FEC 8+2 active on sender immediately.
		vSrv.RCTL().ApplyRemoteTelemetry(relay.TelemetryReport{
			RawLossPermille: 45,
			CongestionState: uint8(relay.CongestionNone),
		}, time.Now())

		mu.Lock()
		videoSender = vSrv
		mu.Unlock()

		go func(senderAddr *net.UDPAddr, dst *net.UDPAddr) {
			buf := make([]byte, 2048)
			for {
				n, from, rerr := proxyConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if from.Port == dst.Port {
					// Drop NACKs so recovery must come from RS-FEC, not RTX.
					if hdr, _, perr := relay.ParsePacket(buf[:n]); perr == nil && hdr.Type == relay.TypeNACK {
						continue
					}
					_, _ = proxyConn.WriteToUDP(buf[:n], senderAddr)
					continue
				}
				if hdr, _, perr := relay.ParsePacket(buf[:n]); perr == nil &&
					hdr.Type == relay.TypeData && hdr.FECM > 0 && hdr.FECIdx == 3 {
					droppedData.Add(1)
					continue
				}
				_, _ = proxyConn.WriteToUDP(buf[:n], dst)
			}
		}(vSrv.LocalAddr(), cAddr)

		return relay.AnnounceResponse{
			Accepted:      true,
			SessionID:     req.SessionID,
			RelayUDPPort:  uint16(proxyConn.LocalAddr().(*net.UDPAddr).Port),
			Mode:          relay.ModePhase2FECRTX,
			BindingCloser: funcCloser(vSrv.Close),
		}, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	defer ctrlSrv.Close()
	go func() { _ = ctrlSrv.Serve() }()

	offer, err := NewOffer(OfferOptions{
		Codecs:           []Codec{CodecHEVC},
		TilesPerFrame:    1,
		Audio:            false,
		ImmediatePlayout: true,
	})
	if err != nil {
		t.Fatal(err)
	}

	stream := NewStream(StreamConfig{
		Offer:  offer,
		Remote: netip.MustParseAddr("127.0.0.1"),
		Local:  netip.MustParseAddr("127.0.0.1"),
		Sink:   noopSink{stopped: make(chan error, 1)},
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Relay: RelayConfig{
			Enabled:        true,
			ControlPort:    ctrlSrv.Addr().(*net.TCPAddr).Port,
			PSK:            pskDecoded,
			Mode:           relay.ModePhase2FECRTX,
			ConnectTimeout: 500 * time.Millisecond,
		},
	})
	defer stream.Close()

	if err := stream.HandleRectangle(buildPortsReply(0, false, 16402, false, 0, false)); err != nil {
		t.Fatalf("HandleRectangle(Ports): %v", err)
	}

	mu.Lock()
	vSrv := videoSender
	mu.Unlock()
	if vSrv == nil {
		t.Fatal("expected videoSender initialized")
	}

	videoProt := newTestSRTPProtector(t, offer.videoReceive[:])
	const ssrc uint32 = 0x33445566
	const totalGroups = 4
	const totalPkts = totalGroups * 8

	payload := make([]byte, 900)
	for i := range payload {
		payload[i] = byte(i*17 + 3)
	}

	for seq := uint64(1); seq <= totalPkts; seq++ {
		payload[0] = 0x40
		payload[1] = 0x01
		payload[2] = byte(seq)
		pkt := videoProt.protect(ssrc, seq, uint32(seq)*1440, payloadTypeHEVC, seq%8 == 0, payload)
		if err := vSrv.SendPacket(relay.LegVideo1, pkt, false, seq%8 == 0); err != nil {
			t.Fatalf("SendPacket(%d): %v", seq, err)
		}
		// Give media.Stream time to decrypt early packets in-place before parity arrives.
		time.Sleep(1 * time.Millisecond)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		st := stream.Stats()
		if st.VideoPackets >= totalPkts && st.RelayFECRecovered >= totalGroups {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	st := stream.Stats()
	if droppedData.Load() != totalGroups {
		t.Fatalf("expected %d dropped data packets, got %d", totalGroups, droppedData.Load())
	}
	if st.AuthFailures != 0 {
		t.Fatalf("RS-FEC recovery corrupted SRTP packets (in-place decryption race): AuthFailures=%d", st.AuthFailures)
	}
	if st.RelayFECRecovered < totalGroups {
		t.Fatalf("expected >= %d FEC recoveries, got %d (VideoPackets=%d)", totalGroups, st.RelayFECRecovered, st.VideoPackets)
	}
	if st.VideoPackets != totalPkts {
		t.Fatalf("expected all %d SRTP video packets authenticated & received, got %d", totalPkts, st.VideoPackets)
	}
}

type funcCloser func() error

func (f funcCloser) Close() error { return f() }

// Test 5 (P1-5): Server-initiated disconnect of :5902 keepConn closes ControlSession.Done()
// in <200ms, triggers immediate Stream restart (without waiting 10s), and causes same-port
// handlePorts to rebuild the relay transport rather than reusing the dead session (and also
// rebuilds when s.restarts > 0 during silence/NAT-rebind recovery).
func TestStreamRelayControlDisconnectAndSamePortRebuild(t *testing.T) {
	const pskHex = "11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff"
	pskDecoded, err := hex.DecodeString(pskHex)
	if err != nil {
		t.Fatal(err)
	}

	var (
		announceCount atomic.Int32
		senderMu      sync.Mutex
		videoSender   *relay.SenderRelay
	)
	ctrlSrv, err := relay.NewControlServer("127.0.0.1:0", []byte(pskHex), func(req relay.AnnounceRequest, _ net.Addr) (relay.AnnounceResponse, error) {
		announceCount.Add(1)
		cAddr, err := net.ResolveUDPAddr("udp", req.ClientUDPAddr)
		if err != nil {
			return relay.AnnounceResponse{}, err
		}
		vSrv, err := relay.NewSenderRelay(relay.SenderConfig{
			SessionID:  req.SessionID,
			Mode:       req.Mode,
			ListenAddr: "127.0.0.1:0",
			RemoteAddr: cAddr,
		})
		if err != nil {
			return relay.AnnounceResponse{}, err
		}
		senderMu.Lock()
		videoSender = vSrv
		senderMu.Unlock()
		return relay.AnnounceResponse{
			Accepted:      true,
			SessionID:     req.SessionID,
			RelayUDPPort:  uint16(vSrv.LocalAddr().Port),
			Mode:          req.Mode,
			BindingCloser: funcCloser(vSrv.Close),
		}, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	defer ctrlSrv.Close()
	go func() { _ = ctrlSrv.Serve() }()

	// Local TCP proxy in front of ctrlSrv so we can forcibly close the active :5902
	// keepConn from the server side while keeping ctrlSrv running for reconnect.
	proxyLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer proxyLn.Close()

	var (
		connMu     sync.Mutex
		activePair [2]net.Conn
	)
	go func() {
		for {
			cli, err := proxyLn.Accept()
			if err != nil {
				return
			}
			srv, err := net.Dial("tcp", ctrlSrv.Addr().String())
			if err != nil {
				_ = cli.Close()
				continue
			}
			connMu.Lock()
			activePair = [2]net.Conn{cli, srv}
			connMu.Unlock()
			go func(a, b net.Conn) {
				_, _ = io.Copy(b, a)
				_ = b.Close()
			}(cli, srv)
			go func(a, b net.Conn) {
				_, _ = io.Copy(a, b)
				_ = a.Close()
			}(cli, srv)
		}
	}()
	dropServerKeepConn := func() {
		connMu.Lock()
		pair := activePair
		connMu.Unlock()
		if pair[0] != nil {
			_ = pair[0].Close()
		}
		if pair[1] != nil {
			_ = pair[1].Close()
		}
	}

	offer, err := NewOffer(OfferOptions{
		Codecs:           []Codec{CodecHEVC},
		TilesPerFrame:    1,
		Audio:            false,
		ImmediatePlayout: true,
	})
	if err != nil {
		t.Fatal(err)
	}

	restartedCh := make(chan struct{}, 4)
	stream := NewStream(StreamConfig{
		Offer:  offer,
		Remote: netip.MustParseAddr("127.0.0.1"),
		Local:  netip.MustParseAddr("127.0.0.1"),
		Sink:   noopSink{stopped: make(chan error, 1)},
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Restart: func() bool {
			select {
			case restartedCh <- struct{}{}:
			default:
			}
			return true
		},
		Relay: RelayConfig{
			Enabled:        true,
			ControlPort:    proxyLn.Addr().(*net.TCPAddr).Port,
			PSK:            pskDecoded,
			Mode:           relay.ModePhase2FECRTX,
			ConnectTimeout: 500 * time.Millisecond,
		},
	})
	defer stream.Close()

	portsPayload := buildPortsReply(0, false, 16402, false, 0, false)
	if err := stream.HandleRectangle(portsPayload); err != nil {
		t.Fatalf("initial HandleRectangle(Ports): %v", err)
	}
	if got := announceCount.Load(); got != 1 {
		t.Fatalf("announceCount = %d, want 1", got)
	}

	stream.access.Lock()
	firstRelay := stream.relay
	stream.access.Unlock()
	if firstRelay == nil {
		t.Fatal("expected stream.relay to be initialized")
	}
	firstSessionID := firstRelay.sessionID
	ctrlDone := firstRelay.ControlDone()
	if ctrlDone == nil {
		t.Fatal("expected non-nil ControlDone()")
	}
	if firstRelay.ControlClosed() {
		t.Fatal("expected ControlClosed() == false before server disconnect")
	}

	// 1. Server forcibly disconnects :5902 keepConn.
	tDrop := time.Now()
	dropServerKeepConn()

	select {
	case <-ctrlDone:
		if elapsed := time.Since(tDrop); elapsed > 200*time.Millisecond {
			t.Fatalf("ControlSession.Done() took %v, want < 200ms", elapsed)
		}
	case <-time.After(200 * time.Millisecond):
		t.Fatal("ControlSession.Done() did not close within 200ms after server disconnect")
	}
	if !firstRelay.ControlClosed() {
		t.Fatal("expected ControlClosed() == true after server disconnect")
	}

	// 2. Stream must trigger immediate Restart (far below 10s silence timeout).
	select {
	case <-restartedCh:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("Stream did not trigger immediate Restart after control connection closed")
	}

	// 3. Same-port handlePorts MUST rebuild the relay rather than reusing the dead session.
	if err := stream.HandleRectangle(portsPayload); err != nil {
		t.Fatalf("same-port rebuild HandleRectangle(Ports): %v", err)
	}
	if got := announceCount.Load(); got != 2 {
		t.Fatalf("expected announceCount == 2 after control-closed same-port rebuild, got %d", got)
	}

	stream.access.Lock()
	secondRelay := stream.relay
	stream.access.Unlock()
	if secondRelay == nil || secondRelay == firstRelay {
		t.Fatal("expected stream.relay to be replaced with a new relayTransport")
	}
	if secondRelay.sessionID == firstSessionID {
		t.Fatalf("expected new relay sessionID, still %d", secondRelay.sessionID)
	}
	if secondRelay.ControlClosed() {
		t.Fatal("expected rebuilt relay ControlClosed() == false")
	}

	// Verify media packets flow end-to-end on the rebuilt relay session.
	senderMu.Lock()
	vSrv2 := videoSender
	senderMu.Unlock()
	videoProt := newTestSRTPProtector(t, offer.videoReceive[:])
	const ssrc uint32 = 0x55667788
	for seq := uint64(1); seq <= 6; seq++ {
		pkt := videoProt.protect(ssrc, seq, uint32(seq)*1440, payloadTypeHEVC, seq == 6, []byte{0x40, 0x01, byte(seq), 0xbb})
		if err := vSrv2.SendPacket(relay.LegVideo1, pkt, false, seq == 6); err != nil {
			t.Fatalf("vSrv2.SendPacket(%d): %v", seq, err)
		}
		time.Sleep(2 * time.Millisecond)
	}
	deadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(deadline) {
		if stream.Stats().VideoPackets >= 6 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if got := stream.Stats().VideoPackets; got < 6 {
		t.Fatalf("expected >= 6 VideoPackets after relay rebuild, got %d", got)
	}

	// 4. Even if :5902 TCP is still open, same-port handlePorts during silence/reconnect
	// recovery (s.restarts > 0) must also rebuild the relay session (e.g. NAT port rebind).
	stream.access.Lock()
	stream.restarts = 1
	stream.access.Unlock()
	if err := stream.HandleRectangle(portsPayload); err != nil {
		t.Fatalf("restarts>0 same-port rebuild HandleRectangle(Ports): %v", err)
	}
	if got := announceCount.Load(); got != 3 {
		t.Fatalf("expected announceCount == 3 after restarts>0 same-port rebuild, got %d", got)
	}
	stream.access.Lock()
	thirdRelay := stream.relay
	stream.access.Unlock()
	if thirdRelay == nil || thirdRelay == secondRelay {
		t.Fatal("expected stream.relay to be rebuilt when s.restarts > 0")
	}
}
