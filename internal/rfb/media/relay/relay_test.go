package relay

import (
	"bytes"
	"context"
	"errors"
	"math/rand"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

func TestProtocolHeaderRoundtripAndMTU(t *testing.T) {
	if HeaderSize != 20 {
		t.Fatalf("expected HeaderSize=20, got %d", HeaderSize)
	}
	if ParityHeaderSize != 22 {
		t.Fatalf("expected ParityHeaderSize=22, got %d", ParityHeaderSize)
	}

	// Data packet exact 20-byte outer header roundtrip.
	payload := make([]byte, MaxPayloadSize)
	for i := range payload {
		payload[i] = byte(i*31 + 7)
	}
	origHdr := Header{
		Magic:      ProtocolMagic,
		Version:    ProtocolVersion,
		Type:       TypeData,
		SessionID:  0xDEADBEEF,
		LegID:      LegVideo1,
		Flags:      FlagFrameEnd | FlagFECEnabled,
		OuterSeq:   0x12345678,
		FECGroupID: 0xABCD,
		FECIdx:     3,
		FECK:       8,
		FECM:       2,
		Reserved:   0,
	}
	wire, err := AppendPacket(nil, origHdr, payload)
	if err != nil {
		t.Fatalf("AppendPacket(Data) failed: %v", err)
	}
	if len(wire) != HeaderSize+len(payload) {
		t.Fatalf("wire len=%d, want %d", len(wire), HeaderSize+len(payload))
	}
	decHdr, decPayload, err := ParsePacket(wire)
	if err != nil {
		t.Fatalf("ParsePacket(Data) failed: %v", err)
	}
	origHdr.OrigLen = uint16(len(payload))
	if decHdr != origHdr {
		t.Fatalf("header mismatch: got %+v, want %+v", decHdr, origHdr)
	}
	if !bytes.Equal(decPayload, payload) {
		t.Fatal("data payload mismatch")
	}

	// MTU safety enforcement (> 1440B must fail).
	oversized := make([]byte, MaxPayloadSize+1)
	if _, err := AppendPacket(nil, origHdr, oversized); !errors.Is(err, ErrPayloadTooLarge) {
		t.Fatalf("expected ErrPayloadTooLarge for %dB payload, got %v", len(oversized), err)
	}

	// FECParity packet with 2-byte OrigLen alignment prefix (22-byte framing).
	parityHdr := Header{
		Type:       TypeFECParity,
		SessionID:  0xCAFEBABE,
		LegID:      LegVideo2,
		Flags:      FlagFECEnabled | FlagPartialFlush,
		OuterSeq:   999,
		FECGroupID: 42,
		FECIdx:     1,
		FECK:       5,
		FECM:       2,
		OrigLen:    1350,
	}
	parityShard := make([]byte, 1352)
	for i := range parityShard {
		parityShard[i] = byte(i ^ 0x5A)
	}
	pWire, err := AppendPacket(nil, parityHdr, parityShard)
	if err != nil {
		t.Fatalf("AppendPacket(FECParity) failed: %v", err)
	}
	if len(pWire) != ParityHeaderSize+len(parityShard) {
		t.Fatalf("parity wire len=%d, want %d", len(pWire), ParityHeaderSize+len(parityShard))
	}
	decPHdr, decPShard, err := ParsePacket(pWire)
	if err != nil {
		t.Fatalf("ParsePacket(FECParity) failed: %v", err)
	}
	if decPHdr.OrigLen != 1350 || decPHdr.OuterSeq != 999 || decPHdr.FECK != 5 || decPHdr.FECM != 2 {
		t.Fatalf("parity header mismatch: %+v", decPHdr)
	}
	if !bytes.Equal(decPShard, parityShard) {
		t.Fatal("parity shard bytes mismatch")
	}

	// NACK, Ping, Pong, Telemetry roundtrips.
	seqs := []uint32{10, 11, 13, 15, 74, 200, 201, 205}
	blocks := PackNACKBlocks(seqs)
	nackBuf := AppendNACKPayload(nil, blocks)
	parsedBlocks, err := ParseNACKPayload(nackBuf)
	if err != nil {
		t.Fatalf("ParseNACKPayload: %v", err)
	}
	expanded := ExpandNACKBlocks(parsedBlocks)
	if len(expanded) != len(seqs) {
		t.Fatalf("expanded NACK len=%d, want %d (%v)", len(expanded), len(seqs), expanded)
	}
	for i := range seqs {
		if expanded[i] != seqs[i] {
			t.Fatalf("NACK seq[%d]=%d, want %d", i, expanded[i], seqs[i])
		}
	}

	ping := ControlPing{SendTimeNS: 1234567890123, ProbeSeq: 77, RTTUS: 15400}
	p2, err := ParsePingPayload(AppendPingPayload(nil, ping))
	if err != nil || p2 != ping {
		t.Fatalf("ping roundtrip failed: %+v err=%v", p2, err)
	}
	pong := ControlPong{SendTimeNS: 1234567890123, RecvTimeNS: 1234567999999, ProbeSeq: 77}
	po2, err := ParsePongPayload(AppendPongPayload(nil, pong))
	if err != nil || po2 != pong {
		t.Fatalf("pong roundtrip failed: %+v err=%v", po2, err)
	}
	tel := TelemetryReport{
		TimestampNS:             999888777,
		RawLossPermille:         83,
		UnrecoveredLossPermille: 2,
		MaxBurstLen:             4,
		CongestionState:         uint8(CongestionActive),
		CleanOWRDUS:             41200,
		PhysicalOWRDUS:          41500,
		RTTUS:                   15200,
		FECRecovered:            321,
		RTXRecovered:            19,
		RecommendedM:            0,
		BurstAvgTenths:          32,
	}
	tel2, err := ParseTelemetryPayload(AppendTelemetryPayload(nil, tel))
	if err != nil || tel2 != tel {
		t.Fatalf("telemetry roundtrip failed: %+v err=%v", tel2, err)
	}
}

func TestRSFECAllErasureCombinationsVariableLength(t *testing.T) {
	codec := NewRSCodec()
	rng := rand.New(rand.NewSource(42))

	// Zero-overhead passthrough when m == 0.
	dummy := [][]byte{[]byte("hello"), []byte("world")}
	parity, maxLen, err := codec.EncodeGroup(dummy, 0)
	if err != nil || parity != nil || maxLen != 0 {
		t.Fatalf("m=0 should be zero-overhead passthrough, got parity=%v maxLen=%d err=%v", parity, maxLen, err)
	}

	// Build k=8 packets with wildly variable sizes including 0B, 1B, and MaxPayloadSize (1440B).
	lengths := []int{0, 1, 17, 513, 900, 1111, 1349, MaxPayloadSize}
	k, m := 8, 4
	orig := make([][]byte, k)
	for j, l := range lengths {
		b := make([]byte, l)
		rng.Read(b)
		orig[j] = b
	}

	parity, maxOrigLen, err := codec.EncodeGroup(orig, m)
	if err != nil {
		t.Fatalf("EncodeGroup(8+4) failed: %v", err)
	}
	if maxOrigLen != MaxPayloadSize || len(parity) != m {
		t.Fatalf("unexpected maxOrigLen=%d len(parity)=%d", maxOrigLen, len(parity))
	}

	// Exhaustively test ALL combinations of 1, 2, 3, and 4 erasures across the k+m=12 shards!
	// Total combinations: C(12,1) + C(12,2) + C(12,3) + C(12,4) = 12 + 66 + 220 + 495 = 793!
	total := k + m
	tested := 0
	var testComb func(start, need int, erased []int)
	testComb = func(start, need int, erased []int) {
		if need == 0 {
			tested++
			dataIn := make([][]byte, k)
			parityIn := make([][]byte, m)
			copy(dataIn, orig)
			copy(parityIn, parity)
			for _, idx := range erased {
				if idx < k {
					dataIn[idx] = nil
				} else {
					parityIn[idx-k] = nil
				}
			}
			complete, _, err := codec.DecodeGroup(k, m, dataIn, parityIn, maxOrigLen)
			if err != nil {
				t.Fatalf("DecodeGroup failed for erased=%v: %v", erased, err)
			}
			for j := 0; j < k; j++ {
				if !bytes.Equal(complete[j], orig[j]) {
					t.Fatalf("erased=%v shard %d mismatch: got len=%d want len=%d", erased, j, len(complete[j]), len(orig[j]))
				}
			}
			return
		}
		for i := start; i <= total-need; i++ {
			testComb(i+1, need-1, append(erased, i))
		}
	}
	for numErase := 1; numErase <= m; numErase++ {
		testComb(0, numErase, nil)
	}
	if tested != 793 {
		t.Fatalf("expected 793 erasure combinations, tested %d", tested)
	}

	// Also verify k=16, m=8 maximum capacity (erasing 8 data shards including the longest).
	orig16 := make([][]byte, 16)
	for j := 0; j < 16; j++ {
		b := make([]byte, 200+j*77)
		rng.Read(b)
		orig16[j] = b
	}
	p16, max16, err := codec.EncodeGroup(orig16, 8)
	if err != nil {
		t.Fatalf("EncodeGroup(16+8) failed: %v", err)
	}
	d16 := make([][]byte, 16)
	copy(d16, orig16)
	for _, drop := range []int{0, 2, 5, 7, 10, 12, 14, 15} {
		d16[drop] = nil
	}
	comp16, recIdx, err := codec.DecodeGroup(16, 8, d16, p16, max16)
	if err != nil {
		t.Fatalf("DecodeGroup(16+8) failed: %v", err)
	}
	if len(recIdx) != 8 {
		t.Fatalf("expected 8 recovered shards, got %d", len(recIdx))
	}
	for j := 0; j < 16; j++ {
		if !bytes.Equal(comp16[j], orig16[j]) {
			t.Fatalf("16+8 shard %d bit-for-bit mismatch", j)
		}
	}

	// Verify partial-group flush (actualK=1, 3, 5) with dynamic m=1..4.
	for _, pk := range []int{1, 3, 5} {
		for _, pm := range []int{1, 2, 3, 4} {
			sub := orig[:pk]
			pp, pMax, err := codec.EncodeGroup(sub, pm)
			if err != nil {
				t.Fatalf("partial EncodeGroup(%d+%d): %v", pk, pm, err)
			}
			dropCount := min(pk, pm)
			dSub := make([][]byte, pk)
			copy(dSub, sub)
			for j := 0; j < dropCount; j++ {
				dSub[j] = nil
			}
			rec, _, err := codec.DecodeGroup(pk, pm, dSub, pp, pMax)
			if err != nil {
				t.Fatalf("partial DecodeGroup(%d+%d): %v", pk, pm, err)
			}
			for j := 0; j < pk; j++ {
				if !bytes.Equal(rec[j], sub[j]) {
					t.Fatalf("partial %d+%d shard %d mismatch", pk, pm, j)
				}
			}
		}
	}
}

func TestDedupWindowConcurrentZeroDuplicates(t *testing.T) {
	w := NewDedupWindow()

	// Test 32-bit wrap-around seamlessly across 0xFFFFFFF0..0x00000020.
	start := uint32(0xFFFFFFF0)
	for i := uint32(0); i < 64; i++ {
		seq := start + i
		if !w.TryAccept(seq) {
			t.Fatalf("first accept failed for wrap seq 0x%x", seq)
		}
		if w.TryAccept(seq) {
			t.Fatalf("duplicate erroneously accepted for wrap seq 0x%x", seq)
		}
	}

	// Test 4096-packet window boundary.
	w2 := NewDedupWindow()
	if !w2.TryAccept(1) {
		t.Fatal("seq 1 should accept")
	}
	if !w2.TryAccept(4096) {
		t.Fatal("seq 4096 should accept")
	}
	// Distance = 4096 - 1 = 4095 < 4096 -> already seen, must reject.
	if w2.TryAccept(1) {
		t.Fatal("seq 1 duplicate must reject")
	}
	// Seq 2 was skipped -> distance = 4094 < 4096 -> must accept once!
	if !w2.TryAccept(2) {
		t.Fatal("seq 2 out-of-order within window should accept")
	}
	if w2.TryAccept(2) {
		t.Fatal("seq 2 second time must reject")
	}
	// Advance to 5000: seq 500 is distance 4500 >= 4096 -> stale, must reject!
	if !w2.TryAccept(5000) {
		t.Fatal("seq 5000 should accept")
	}
	if w2.TryAccept(500) {
		t.Fatal("stale seq 500 must reject")
	}

	// Concurrent arrival race: Original + FEC + RTX goroutines racing for the same 2000 seqs!
	const numSeqs = 2000
	w3 := NewDedupWindow()
	var acceptCounts [numSeqs + 1]atomic.Int32
	var wg sync.WaitGroup
	for worker := 0; worker < 3; worker++ {
		wg.Add(1)
		go func(offset int) {
			defer wg.Done()
			for i := 1; i <= numSeqs; i++ {
				seq := uint32(i)
				if offset == 1 && i%2 == 0 {
					// Slightly scrambled order simulating FEC batch arrival.
					seq = uint32(i - 1)
				}
				if w3.TryAccept(seq) {
					acceptCounts[seq].Add(1)
				}
				if offset == 1 && i%2 == 0 {
					if w3.TryAccept(uint32(i)) {
						acceptCounts[i].Add(1)
					}
				}
			}
		}(worker)
	}
	wg.Wait()

	for i := 1; i <= numSeqs; i++ {
		if c := acceptCounts[i].Load(); c != 1 {
			t.Fatalf("seq %d accepted %d times, want strictly 1", i, c)
		}
	}
	acc, dup, _ := w3.Stats()
	if acc != numSeqs || dup < numSeqs*2 {
		t.Fatalf("unexpected dedup stats: accepted=%d dupBlocked=%d", acc, dup)
	}
}

func TestRTXBufferAndGapDetector(t *testing.T) {
	t0 := time.Now()
	buf := NewRTXBuffer(RTXBufferConfig{
		Capacity:   64,
		MaxAge:     250 * time.Millisecond,
		MaxRetries: 2,
	})
	hdr := Header{Type: TypeData, OuterSeq: 42, LegID: LegVideo1, FECGroupID: 5, FECIdx: 2, FECK: 8, FECM: 2}
	payload := []byte("opaque-srtp-packet-42")
	buf.Store(hdr, payload, t0)

	// 1st RTX succeeds immediately.
	h1, p1, ok := buf.LookupForRTX(42, t0.Add(20*time.Millisecond), 15*time.Millisecond)
	if !ok || h1.Type != TypeRTX || !bytes.Equal(p1, payload) {
		t.Fatalf("first RTX lookup failed: ok=%v hdr=%+v", ok, h1)
	}
	// Too soon (RTT pacing = 0.8 * 15ms = 12ms): must be rate-limited!
	if _, _, ok := buf.LookupForRTX(42, t0.Add(25*time.Millisecond), 15*time.Millisecond); ok {
		t.Fatal("expected RTT pacing to block immediate retry")
	}
	// 2nd RTX after pacing interval succeeds.
	if _, _, ok := buf.LookupForRTX(42, t0.Add(35*time.Millisecond), 15*time.Millisecond); !ok {
		t.Fatal("second RTX after pacing should succeed")
	}
	// 3rd RTX exceeds MaxRetries=2 -> blocked.
	if _, _, ok := buf.LookupForRTX(42, t0.Add(60*time.Millisecond), 15*time.Millisecond); ok {
		t.Fatal("third RTX should be blocked by MaxRetries=2")
	}
	// Age > 250ms expires packet.
	hdrOld := Header{Type: TypeData, OuterSeq: 43}
	buf.Store(hdrOld, payload, t0)
	if _, _, ok := buf.LookupForRTX(43, t0.Add(260*time.Millisecond), 15*time.Millisecond); ok {
		t.Fatal("expired packet (>250ms) must not be retransmitted")
	}

	// Receiver GapDetector smart reorder grace timer.
	gd := NewGapDetector(GapDetectorConfig{
		ReorderGrace: 4 * time.Millisecond,
		FECWaitGrace: 5 * time.Millisecond,
		MaxRetries:   2,
	})
	gd.OnOriginalSeq(10, t0, false, nil)
	gd.OnOriginalSeq(13, t0.Add(1*time.Millisecond), false, nil) // gaps: 11, 12
	// Before 4ms grace: zero NACKs emitted!
	if blocks, _ := gd.PollNACKs(t0.Add(3*time.Millisecond), 15*time.Millisecond); len(blocks) != 0 {
		t.Fatalf("expected 0 NACKs during reorder grace, got %v", blocks)
	}
	// Packet 11 arrives late (reordered) -> resolved before NACK!
	if _, wasMissing := gd.MarkReceived(11); !wasMissing {
		t.Fatal("seq 11 should have been missing")
	}
	// After 4ms grace: ONLY seq 12 is NACKed!
	blocks, _ := gd.PollNACKs(t0.Add(6*time.Millisecond), 15*time.Millisecond)
	expanded := ExpandNACKBlocks(blocks)
	if len(expanded) != 1 || expanded[0] != 12 {
		t.Fatalf("expected NACK for [12], got %v", expanded)
	}
}

func TestDualLayerCongestionController(t *testing.T) {
	now := time.Now()
	ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})

	// 1. Clean LAN (0% loss, stable delay) -> m == 0.
	for seq := uint32(1); seq <= 100; seq++ {
		now = now.Add(1 * time.Millisecond)
		ctrl.OnOriginalPacket(seq, now)
		if seq%10 == 0 {
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)
		}
	}
	if m := ctrl.CurrentM(); m != 0 {
		t.Fatalf("clean LAN should have m=0, got %d", m)
	}

	// 2. Inject 10% random loss with stable 5ms delay -> FEC ramps up dynamically (m >= 3).
	for seq := uint32(101); seq <= 550; seq++ {
		now = now.Add(1 * time.Millisecond)
		if seq%10 == 0 {
			// Dropped physically, recovered via FEC/RTX with 18ms recovery delay!
			// Crucially, recovered packets must NOT poison CleanOWRD!
			ctrl.OnRecoveredPacket(DeliveredRTX, 18*time.Millisecond, now)
			continue
		}
		ctrl.OnOriginalPacket(seq, now)
		if seq%15 == 0 {
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(6*time.Millisecond).UnixNano(), now)
		}
	}
	snap := ctrl.Snapshot()
	if snap.CurrentM < 3 {
		t.Fatalf("expected FEC to ramp to m>=3 under 10%% random loss, got m=%d (rawLoss=%.3f)", snap.CurrentM, snap.Physical.RawLossRate)
	}
	if snap.Logical.CleanOWRD >= 10*time.Millisecond {
		t.Fatalf("recovered packets must NOT poison CleanOWRD; got %v", snap.Logical.CleanOWRD)
	}
	if snap.Logical.RecoveredSamplesExcluded == 0 {
		t.Fatal("expected RecoveredSamplesExcluded > 0")
	}
	if snap.Logical.CongestionSignal != CongestionNone {
		t.Fatalf("expected CongestionNone under stable delay, got %v", snap.Logical.CongestionSignal)
	}

	// 3. Sustained queuing congestion spike (+60ms queue delay + 8% loss):
	// Controller MUST back off FEC FIRST (m -> 0) and flag CongestionActive to Apple RCTL!
	for step := 0; step < 30; step++ {
		now = now.Add(20 * time.Millisecond)
		// Send clean physical timing probes showing +60ms queuing buildup.
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(65*time.Millisecond).UnixNano(), now)
		for p := 0; p < 10; p++ {
			seq := uint32(551 + step*10 + p)
			if p == 0 {
				continue // ~10% drop
			}
			ctrl.OnOriginalPacket(seq, now)
		}
	}
	snapAfter := ctrl.Snapshot()
	if snapAfter.Logical.CongestionSignal != CongestionActive {
		t.Fatalf("expected CongestionActive after +60ms sustained queue, got %v (cleanOWRD=%v)", snapAfter.Logical.CongestionSignal, snapAfter.Logical.CleanOWRD)
	}
	if snapAfter.CurrentM != 0 {
		t.Fatalf("expected FEC backoff to m=0 under active congestion, got m=%d", snapAfter.CurrentM)
	}
	if snapAfter.FECBackoffCount == 0 || snapAfter.CongestionEvents == 0 {
		t.Fatalf("expected congestion backoff counters > 0, got backoff=%d events=%d", snapAfter.FECBackoffCount, snapAfter.CongestionEvents)
	}
	if snapAfter.Logical.RecommendedBitrateScale >= 1.0 {
		t.Fatalf("expected RCTL bitrate reduction signal (< 1.0), got %.2f", snapAfter.Logical.RecommendedBitrateScale)
	}
}

func TestControlChannelAuthAndPorts(t *testing.T) {
	psk := []byte("super-secret-relay-psk-32-bytes!!")
	var receivedReq AnnounceRequest
	srv, err := NewControlServer("127.0.0.1:0", psk, func(req AnnounceRequest, remote net.Addr) (AnnounceResponse, error) {
		receivedReq = req
		return AnnounceResponse{
			Accepted:     true,
			SessionID:    req.SessionID,
			RelayUDPPort: 45123,
			Mode:         req.Mode,
		}, nil
	})
	if err != nil {
		t.Fatalf("NewControlServer: %v", err)
	}
	defer srv.Close()
	go func() { _ = srv.Serve() }()

	// Convert decoded Apple media.Ports into RelayPorts (never sending SRTP keys or RFB creds).
	applePorts := &media.Ports{
		Audio:  media.Leg{Port: 50000, Enabled: true},
		Video:  media.Leg{Port: 50002, Enabled: true, HDR: true},
		Video2: media.Leg{Port: 50004, Enabled: false},
	}
	cli, err := NewControlClient(psk)
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	resp, err := cli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken:  "opaque-ephemeral-session-token-abc123",
		SessionID:     0x11223344,
		Mode:          ModePhase2FECRTX,
		Ports:         RelayPortsFromMedia(applePorts),
		ClientUDPAddr: "127.0.0.1:55555",
	})
	if err != nil {
		t.Fatalf("Announce failed: %v", err)
	}
	if !resp.Accepted || resp.RelayUDPPort != 45123 || resp.SessionID != 0x11223344 {
		t.Fatalf("unexpected AnnounceResponse: %+v", resp)
	}
	roundtripped := receivedReq.Ports.ToMediaPorts()
	if *roundtripped != *applePorts {
		t.Fatalf("ports roundtrip mismatch: got %+v, want %+v", roundtripped, applePorts)
	}

	// Wrong PSK must fail authentication.
	badCli, _ := NewControlClient([]byte("wrong-psk-key"))
	if _, err := badCli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok",
		SessionID:    1,
		Ports:        RelayPortsFromMedia(applePorts),
	}); err == nil {
		t.Fatal("expected authentication failure with wrong PSK")
	}
}

func TestEndToEndUDPTunnelLossAndJitter(t *testing.T) {
	for _, mode := range []RelayMode{ModePhase1RTX, ModePhase2FECRTX} {
		t.Run(mode.String(), func(t *testing.T) {
			const totalPkts = 600
			rng := rand.New(rand.NewSource(12345))

			expected := make([][]byte, totalPkts+1)
			for i := 1; i <= totalPkts; i++ {
				sz := 300 + rng.Intn(1050) // 300..1349B variable payloads
				b := make([]byte, sz)
				rng.Read(b)
				// Embed index in first 4 bytes to verify correspondence.
				b[0] = byte(i >> 24)
				b[1] = byte(i >> 16)
				b[2] = byte(i >> 8)
				b[3] = byte(i)
				expected[i] = b
			}

			var delivMu sync.Mutex
			delivered := make(map[uint32][]byte, totalPkts)
			var dupLeaks atomic.Uint64
			var badCleanFlag atomic.Uint64

			rx, err := NewReceiverRelay(ReceiverConfig{
				SessionID: 0x99887766,
				Mode:      mode,
				OnDeliver: func(legID LegID, seq uint32, payload []byte, meta DeliveryMeta) {
					if meta.Method == DeliveredOriginal && !meta.CleanForRCTL {
						badCleanFlag.Add(1)
					}
					if meta.Method != DeliveredOriginal && meta.CleanForRCTL {
						badCleanFlag.Add(1)
					}
					delivMu.Lock()
					if _, exists := delivered[seq]; exists {
						dupLeaks.Add(1)
					} else {
						cp := make([]byte, len(payload))
						copy(cp, payload)
						delivered[seq] = cp
					}
					delivMu.Unlock()
				},
			})
			if err != nil {
				t.Fatalf("NewReceiverRelay: %v", err)
			}
			defer rx.Close()

			// In-process real UDP lossy & jittery proxy between SenderRelay and ReceiverRelay.
			fwdConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
			if err != nil {
				t.Fatalf("fwdConn: %v", err)
			}
			defer fwdConn.Close()
			revConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
			if err != nil {
				t.Fatalf("revConn: %v", err)
			}
			defer revConn.Close()

			tx, err := NewSenderRelay(SenderConfig{
				SessionID:  0x99887766,
				Mode:       mode,
				RemoteAddr: fwdConn.LocalAddr().(*net.UDPAddr),
				NominalK:   8,
				MaxM:       4,
			})
			if err != nil {
				t.Fatalf("NewSenderRelay: %v", err)
			}
			defer tx.Close()

			// Point ReceiverRelay's reverse traffic to revConn, which forwards to tx.
			rx.senderAddr.Store(revConn.LocalAddr().(*net.UDPAddr))

			stopProxy := make(chan struct{})
			var proxyWg sync.WaitGroup
			// Forward channel: 8% random drop + 6ms base OWD + 0..3ms jitter.
			proxyWg.Add(1)
			go func() {
				defer proxyWg.Done()
				prng := rand.New(rand.NewSource(777))
				buf := make([]byte, 2048)
				for {
					n, _, err := fwdConn.ReadFromUDP(buf)
					if err != nil {
						return
					}
					if prng.Float64() < 0.08 {
						continue // drop!
					}
					pkt := make([]byte, n)
					copy(pkt, buf[:n])
					delay := 6*time.Millisecond + time.Duration(prng.Intn(3000))*time.Microsecond
					time.AfterFunc(delay, func() {
						select {
						case <-stopProxy:
							return
						default:
							_, _ = revConn.WriteToUDP(pkt, rx.LocalAddr())
						}
					})
				}
			}()
			// Reverse channel: 6ms base OWD + 0..2ms jitter.
			proxyWg.Add(1)
			go func() {
				defer proxyWg.Done()
				prng := rand.New(rand.NewSource(888))
				buf := make([]byte, 2048)
				for {
					n, _, err := revConn.ReadFromUDP(buf)
					if err != nil {
						return
					}
					pkt := make([]byte, n)
					copy(pkt, buf[:n])
					delay := 6*time.Millisecond + time.Duration(prng.Intn(2000))*time.Microsecond
					time.AfterFunc(delay, func() {
						select {
						case <-stopProxy:
							return
						default:
							_, _ = fwdConn.WriteToUDP(pkt, tx.LocalAddr())
						}
					})
				}
			}()

			// Stream 600 packets across 24 frames (25 pkts/frame) at ~60fps pacing.
			for f := 0; f < totalPkts/25; f++ {
				for p := 0; p < 25; p++ {
					seq := f*25 + p + 1
					if err := tx.Send(LegVideo1, expected[seq], p == 24); err != nil {
						t.Fatalf("tx.Send(%d): %v", seq, err)
					}
					time.Sleep(200 * time.Microsecond)
				}
				time.Sleep(11 * time.Millisecond)
			}
			tx.FlushAll()

			// Wait for in-flight FEC and RTX rounds to drain cleanly.
			time.Sleep(180 * time.Millisecond)
			rx.Drain()

			close(stopProxy)
			_ = fwdConn.Close()
			_ = revConn.Close()
			proxyWg.Wait()

			if dupLeaks.Load() != 0 {
				t.Fatalf("SRTP duplicate leaks = %d, MUST BE 0", dupLeaks.Load())
			}
			if badCleanFlag.Load() != 0 {
				t.Fatalf("CleanForRCTL classification mismatch count = %d", badCleanFlag.Load())
			}

			delivMu.Lock()
			gotCount := len(delivered)
			for seq, got := range delivered {
				if int(seq) < 1 || int(seq) > totalPkts {
					t.Fatalf("unexpected delivered seq %d", seq)
				}
				if !bytes.Equal(got, expected[seq]) {
					t.Fatalf("seq %d bit-for-bit mismatch!", seq)
				}
			}
			delivMu.Unlock()

			rxM := rx.Metrics()
			txM := tx.Metrics()
			t.Logf("[%s] delivered=%d/%d (%.2f%%) fecRec=%d rtxRec=%d dupBlocked=%d overhead=%.1f%% peakM=%d",
				mode, gotCount, totalPkts, float64(gotCount)*100/float64(totalPkts),
				rxM.FECRecovered, rxM.RTXRecovered, rxM.DuplicatesBlocked, txM.OverheadPct, txM.PeakM)

			if gotCount < int(float64(totalPkts)*0.98) {
				t.Fatalf("delivery too low for %s: %d/%d", mode, gotCount, totalPkts)
			}
			if mode == ModePhase1RTX && txM.ParitySent != 0 {
				t.Fatalf("Phase 1 must send 0 parity packets, sent %d", txM.ParitySent)
			}
			if mode == ModePhase2FECRTX && rxM.FECRecovered == 0 {
				t.Fatalf("Phase 2 should have recovered packets via FEC, got 0 (paritySent=%d peakM=%d)", txM.ParitySent, txM.PeakM)
			}
		})
	}
}
