package relay

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"math/rand"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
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

	// Convert RelayPorts purely inside package relay (zero internal/rfb/media import cycle).
	applePorts := RelayPorts{
		Audio:  RelayPortSpec{Port: 50000, Enabled: true},
		Video:  RelayPortSpec{Port: 50002, Enabled: true, HDR: true},
		Video2: RelayPortSpec{Port: 50004, Enabled: false},
	}
	cli, err := NewControlClient(psk)
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	resp, err := cli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken:  "opaque-ephemeral-session-token-abc123",
		SessionID:     0x11223344,
		Mode:          ModePhase2FECRTX,
		Ports:         applePorts,
		ClientUDPAddr: "127.0.0.1:55555",
	})
	if err != nil {
		t.Fatalf("Announce failed: %v", err)
	}
	if !resp.Accepted || resp.RelayUDPPort != 45123 || resp.SessionID != 0x11223344 || resp.Generation != 1 {
		t.Fatalf("unexpected AnnounceResponse: %+v", resp)
	}
	if receivedReq.Ports != applePorts {
		t.Fatalf("ports roundtrip mismatch: got %+v, want %+v", receivedReq.Ports, applePorts)
	}

	// Wrong PSK must fail authentication.
	badCli, _ := NewControlClient([]byte("wrong-psk-key"))
	if _, err := badCli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok",
		SessionID:    1,
		Ports:        applePorts,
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
				OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
					seq := binary.BigEndian.Uint32(payload[0:4])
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
				OnDeliverMeta: func(legID LegID, seq uint32, payload []byte, meta DeliveryMeta) {
					if meta.Method == DeliveredOriginal && (!meta.CleanForRCTL || meta.Recovered) {
						badCleanFlag.Add(1)
					}
					if meta.Method != DeliveredOriginal && (meta.CleanForRCTL || !meta.Recovered) {
						badCleanFlag.Add(1)
					}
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
			rx.SetSenderAddr(revConn.LocalAddr().(*net.UDPAddr))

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

func TestBidirectionalUplinkFIRAndRTCPBypass(t *testing.T) {
	// Mock local ScreensharingAgent UDP socket receiving uplink SRTCP/FIR from SenderRelay.
	agentConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("agentConn: %v", err)
	}
	defer agentConn.Close()

	relayLocalLeg, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("relayLocalLeg: %v", err)
	}

	type uplinkEvent struct {
		leg     LegID
		payload []byte
		isRTCP  bool
		isFIR   bool
	}
	uplinkCh := make(chan uplinkEvent, 16)

	type downlinkEvent struct {
		leg       LegID
		payload   []byte
		recovered bool
		isRTCP    bool
	}
	downlinkCh := make(chan downlinkEvent, 32)

	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID: 0xAABBCCDD,
		Mode:      ModePhase2FECRTX,
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			cp := make([]byte, len(payload))
			copy(cp, payload)
			downlinkCh <- downlinkEvent{leg: leg, payload: cp, recovered: recovered, isRTCP: isRTCP}
		},
	})
	if err != nil {
		t.Fatalf("NewReceiverRelay: %v", err)
	}
	defer rx.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:      0xAABBCCDD,
		Mode:           ModePhase2FECRTX,
		RemoteAddr:     rx.LocalAddr(),
		AudioDupAlways: true,
		OnUplink: func(leg LegID, payload []byte, isRTCP bool, isFIR bool) {
			cp := make([]byte, len(payload))
			copy(cp, payload)
			uplinkCh <- uplinkEvent{leg: leg, payload: cp, isRTCP: isRTCP, isFIR: isFIR}
		},
	})
	if err != nil {
		t.Fatalf("NewSenderRelay: %v", err)
	}
	defer tx.Close()
	rx.SetSenderAddr(tx.LocalAddr())

	if err := tx.AttachLocalLegUDP(LegVideo1, relayLocalLeg, agentConn.LocalAddr().(*net.UDPAddr)); err != nil {
		t.Fatalf("AttachLocalLegUDP: %v", err)
	}

	// 1. Store pre-FIR packets in SenderRelay's Video1 RTX buffer.
	for i := 0; i < 4; i++ {
		if err := tx.SendPacket(LegVideo1, []byte{0x80, 100, 0, byte(i), 1, 2, 3, 4, 5, 6, 7, 8}, false, false); err != nil {
			t.Fatalf("tx.SendPacket(video): %v", err)
		}
	}
	// Verify seq 1 is currently in RTXBuffer before FIR.
	if _, _, ok := tx.legs[LegVideo1].rtxBuf.LookupForRTX(1, time.Now(), 10*time.Millisecond); !ok {
		t.Fatal("expected seq 1 to exist in RTX buffer before FIR")
	}

	// 2. Send uplink SRTCP RR (non-FIR).
	rrPkt := []byte{0x80, 201, 0, 1, 0x11, 0x22, 0x33, 0x44}
	if err := rx.SendUplink(LegVideo1, rrPkt, true, false); err != nil {
		t.Fatalf("SendUplink(RR): %v", err)
	}
	select {
	case ev := <-uplinkCh:
		if ev.leg != LegVideo1 || !ev.isRTCP || ev.isFIR || !bytes.Equal(ev.payload, rrPkt) {
			t.Fatalf("unexpected RR uplink event: %+v", ev)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for RR uplink")
	}
	// Verify agentConn received the exact RR packet over local UDP.
	_ = agentConn.SetReadDeadline(time.Now().Add(1 * time.Second))
	var localBuf [256]byte
	n, _, err := agentConn.ReadFromUDP(localBuf[:])
	if err != nil || !bytes.Equal(localBuf[:n], rrPkt) {
		t.Fatalf("agentConn RR read mismatch: n=%d err=%v", n, err)
	}

	// 3. Send uplink FIR (duplicated 2x on wire, deduplicated to 1 on SenderRelay, cancels pre-FIR RTX!).
	firPkt := []byte{0x81, 206, 0, 4, 0xAA, 0xBB, 0xCC, 0xDD}
	if err := rx.SendUplink(LegVideo1, firPkt, true, true); err != nil {
		t.Fatalf("SendUplink(FIR): %v", err)
	}
	select {
	case ev := <-uplinkCh:
		if ev.leg != LegVideo1 || !ev.isRTCP || !ev.isFIR || !bytes.Equal(ev.payload, firPkt) {
			t.Fatalf("unexpected FIR uplink event: %+v", ev)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for FIR uplink")
	}
	// Wait briefly and confirm the 2nd duplicate FIR copy is NOT delivered again.
	select {
	case dup := <-uplinkCh:
		t.Fatalf("duplicate FIR copy leaked to OnUplink: %+v", dup)
	case <-time.After(50 * time.Millisecond):
	}
	n, _, err = agentConn.ReadFromUDP(localBuf[:])
	if err != nil || !bytes.Equal(localBuf[:n], firPkt) {
		t.Fatalf("agentConn FIR read mismatch: n=%d err=%v", n, err)
	}
	// Pre-FIR seq 2 MUST now be cancelled in RTXBuffer!
	if _, _, ok := tx.legs[LegVideo1].rtxBuf.LookupForRTX(2, time.Now(), 10*time.Millisecond); ok {
		t.Fatal("expected pre-FIR seq 2 to be cancelled in RTX buffer after uplink FIR")
	}
	if tx.Metrics().FIRCancellations == 0 || tx.Metrics().UplinkDupBlocked == 0 {
		t.Fatalf("expected FIR cancellation & dup block counters > 0, got %+v", tx.Metrics())
	}

	// 4. Downlink SRTCP bypasses FEC and arrives with isRTCP=true, while LegAudio 1+1 dup works even under CongestionActive!
	tx.rctl.ApplyRemoteTelemetry(TelemetryReport{
		RawLossPermille: 100,
		CongestionState: uint8(CongestionActive),
	}, time.Now())
	if tx.rctl.CurrentM() != 0 {
		t.Fatalf("video FEC should back off to m=0 under CongestionActive, got %d", tx.rctl.CurrentM())
	}

	srPkt := []byte{0x80, 200, 0, 6, 0xDE, 0xAD, 0xBE, 0xEF}
	if err := tx.SendPacket(LegVideo1, srPkt, true, false); err != nil {
		t.Fatalf("tx.SendPacket(SRTCP): %v", err)
	}
	audioPkt := []byte{0x80, 101, 0, 9, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x99}
	if err := tx.SendPacket(LegAudio, audioPkt, false, false); err != nil {
		t.Fatalf("tx.SendPacket(Audio): %v", err)
	}

	var gotSR, gotAudio bool
	deadline := time.After(1 * time.Second)
	for !(gotSR && gotAudio) {
		select {
		case ev := <-downlinkCh:
			if ev.leg == LegVideo1 && ev.isRTCP && bytes.Equal(ev.payload, srPkt) {
				gotSR = true
			}
			if ev.leg == LegAudio && !ev.isRTCP && bytes.Equal(ev.payload, audioPkt) {
				gotAudio = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for SRTCP(%v) and Audio(%v)", gotSR, gotAudio)
		}
	}
	dupDeadline := time.Now().Add(200 * time.Millisecond)
	for tx.Metrics().AudioDupSent == 0 && time.Now().Before(dupDeadline) {
		time.Sleep(2 * time.Millisecond)
	}
	if tx.Metrics().AudioDupSent == 0 {
		t.Fatal("expected LegAudio 1+1 duplication to bypass video CongestionActive throttling")
	}
	if tx.Metrics().ParitySent != 0 {
		t.Fatalf("expected 0 video parity packets for RTCP/audio/CongestionActive, got %d", tx.Metrics().ParitySent)
	}
}

func TestStrictSessionAndPeerValidation(t *testing.T) {
	// Zero SessionID in non-Raw mode must fail fast.
	if _, err := NewSenderRelay(SenderConfig{Mode: ModePhase1RTX, SessionID: 0}); !errors.Is(err, ErrInvalidSessionID) {
		t.Fatalf("expected ErrInvalidSessionID for SenderRelay, got %v", err)
	}
	if _, err := NewReceiverRelay(ReceiverConfig{Mode: ModePhase1RTX, SessionID: 0}); !errors.Is(err, ErrInvalidSessionID) {
		t.Fatalf("expected ErrInvalidSessionID for ReceiverRelay, got %v", err)
	}

	var deliveredCount atomic.Int32
	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID: 0x12345678,
		Mode:      ModePhase2FECRTX,
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			deliveredCount.Add(1)
		},
	})
	if err != nil {
		t.Fatalf("NewReceiverRelay: %v", err)
	}
	defer rx.Close()

	// Rogue attacker socket sends garbage + wrong SessionID BEFORE valid peer learns.
	attacker, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("attacker sock: %v", err)
	}
	defer attacker.Close()

	// 1. Bad magic -> must NOT learn attacker as peer!
	_, _ = attacker.WriteToUDP([]byte("not-a-valid-relay-packet-at-all"), rx.LocalAddr())
	// 2. Valid magic/version, wrong SessionID -> must NOT learn attacker or touch dedup/FEC!
	badWire, _ := AppendPacket(nil, Header{
		Type:      TypeData,
		SessionID: 0xDEADBEEF,
		LegID:     LegVideo1,
		OuterSeq:  1,
	}, []byte("spoofed-wrong-session"))
	_, _ = attacker.WriteToUDP(badWire, rx.LocalAddr())
	time.Sleep(30 * time.Millisecond)

	if rx.peer.addr() != nil {
		t.Fatalf("attacker hijacked peer learning before valid SessionID: %v", rx.peer.addr())
	}
	if deliveredCount.Load() != 0 {
		t.Fatalf("spoofed packets were delivered: %d", deliveredCount.Load())
	}

	// 3. Legitimate sender sends valid SessionID -> one-shot peer learning locks onto tx!
	tx, err := NewSenderRelay(SenderConfig{
		SessionID:  0x12345678,
		Mode:       ModePhase2FECRTX,
		RemoteAddr: rx.LocalAddr(),
	})
	if err != nil {
		t.Fatalf("NewSenderRelay: %v", err)
	}
	defer tx.Close()

	if err := tx.Send(LegVideo1, []byte("legit-packet-1"), true); err != nil {
		t.Fatalf("tx.Send: %v", err)
	}
	time.Sleep(40 * time.Millisecond)
	rx.Drain()
	if deliveredCount.Load() != 1 {
		t.Fatalf("expected 1 legit delivery, got %d", deliveredCount.Load())
	}

	// 4. Now attacker guesses exact SessionID 0x12345678 and sends from a DIFFERENT UDP port!
	// Must be REJECTED because peer is already locked to tx.LocalAddr()!
	spoofWire, _ := AppendPacket(nil, Header{
		Type:      TypeData,
		SessionID: 0x12345678,
		LegID:     LegVideo1,
		OuterSeq:  2,
	}, []byte("spoofed-same-session-wrong-peer"))
	_, _ = attacker.WriteToUDP(spoofWire, rx.LocalAddr())
	time.Sleep(40 * time.Millisecond)
	rx.Drain()

	if deliveredCount.Load() != 1 {
		t.Fatalf("spoofed packet from wrong peer was delivered! count=%d", deliveredCount.Load())
	}
	if rx.Metrics().RejectedPackets < 3 {
		t.Fatalf("expected >= 3 rejected packets, got %d", rx.Metrics().RejectedPackets)
	}

	// 5. After authenticated control-channel RebindPeer to attacker's addr, it is accepted.
	rx.RebindPeer(attacker.LocalAddr().(*net.UDPAddr))
	_, _ = attacker.WriteToUDP(spoofWire, rx.LocalAddr())
	time.Sleep(40 * time.Millisecond)
	rx.Drain()
	if deliveredCount.Load() != 2 {
		t.Fatalf("expected delivery after authenticated RebindPeer, got %d", deliveredCount.Load())
	}
}

type mockBindingCloser struct {
	closed atomic.Int32
}

func (m *mockBindingCloser) Close() error {
	m.closed.Add(1)
	return nil
}

func TestControlServerGenerationPortBoundsAndLifecycle(t *testing.T) {
	psk := []byte("control-lifecycle-test-psk-32b!!")
	var (
		mu       sync.Mutex
		bindings []*mockBindingCloser
	)

	srv, err := NewControlServer("127.0.0.1:0", psk, func(req AnnounceRequest, remote net.Addr) (AnnounceResponse, error) {
		mu.Lock()
		// Verify any prior binding was ALREADY closed before handler runs on re-bind!
		for i, prev := range bindings {
			if prev.closed.Load() == 0 {
				mu.Unlock()
				return AnnounceResponse{}, errors.New("previous binding was not closed before new handler ran: idx=" + string(rune('0'+i)))
			}
		}
		b := &mockBindingCloser{}
		bindings = append(bindings, b)
		mu.Unlock()
		return AnnounceResponse{
			Accepted:      true,
			SessionID:     req.SessionID,
			RelayUDPPort:  5903,
			Mode:          req.Mode,
			BindingCloser: b,
		}, nil
	})
	if err != nil {
		t.Fatalf("NewControlServer: %v", err)
	}
	defer srv.Close()
	go func() { _ = srv.Serve() }()

	cli, err := NewControlClient(psk)
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}

	// 1. Privileged port (< 1024) must be rejected.
	if err := (RelayPorts{Video: RelayPortSpec{Port: 80, Enabled: true}}).Validate(); !errors.Is(err, ErrControlInvalidPort) {
		t.Fatalf("expected ErrControlInvalidPort for port 80, got %v", err)
	}
	if _, err := cli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok",
		SessionID:    1,
		Ports:        RelayPorts{Video: RelayPortSpec{Port: 500, Enabled: true}},
	}); !errors.Is(err, ErrControlInvalidPort) {
		t.Fatalf("expected ErrControlInvalidPort for port 500, got %v", err)
	}

	validPorts := RelayPorts{
		Video: RelayPortSpec{Port: 50002, Enabled: true},
		Audio: RelayPortSpec{Port: 50000, Enabled: true},
	}

	// 2. Open KeepAlive session gen=5.
	sess1, resp1, err := cli.OpenSession(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok-1",
		SessionID:    0x101,
		Generation:   5,
		Mode:         ModePhase2FECRTX,
		Ports:        validPorts,
	})
	if err != nil || resp1.Generation != 5 {
		t.Fatalf("OpenSession gen=5 failed: resp=%+v err=%v", resp1, err)
	}

	// 3. Stale generation (<= 5) MUST be rejected WITHOUT closing active gen=5 binding!
	if _, err := cli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok-stale",
		SessionID:    0x102,
		Generation:   5,
		Mode:         ModePhase2FECRTX,
		Ports:        validPorts,
	}); !errors.Is(err, ErrControlRejected) {
		t.Fatalf("expected ErrControlRejected for duplicate gen=5, got %v", err)
	}
	if _, err := cli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok-older",
		SessionID:    0x103,
		Generation:   3,
		Mode:         ModePhase2FECRTX,
		Ports:        validPorts,
	}); !errors.Is(err, ErrControlRejected) {
		t.Fatalf("expected ErrControlRejected for older gen=3, got %v", err)
	}

	mu.Lock()
	if len(bindings) != 1 || bindings[0].closed.Load() != 0 {
		t.Fatalf("stale generation disrupted active binding! count=%d closed=%d", len(bindings), bindings[0].closed.Load())
	}
	mu.Unlock()

	// 4. Higher generation (gen=6) replaces gen=5 and closes binding[0] cleanly BEFORE binding[1].
	sess2, resp2, err := cli.OpenSession(context.Background(), srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok-2",
		SessionID:    0x202,
		Generation:   6,
		Mode:         ModePhase2FECRTX,
		Ports:        validPorts,
	})
	if err != nil || resp2.Generation != 6 {
		t.Fatalf("OpenSession gen=6 failed: resp=%+v err=%v", resp2, err)
	}
	_ = sess1.Close() // Closing stale sess1 must NOT close gen=6 binding!
	time.Sleep(30 * time.Millisecond)

	mu.Lock()
	if bindings[0].closed.Load() != 1 || bindings[1].closed.Load() != 0 {
		t.Fatalf("unexpected close counts after replacement: b0=%d b1=%d", bindings[0].closed.Load(), bindings[1].closed.Load())
	}
	mu.Unlock()

	// 5. Closing active KeepAlive session sess2 immediately tears down binding[1]!
	_ = sess2.Close()
	deadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		c := bindings[1].closed.Load()
		mu.Unlock()
		if c == 1 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	mu.Lock()
	if bindings[1].closed.Load() != 1 {
		t.Fatalf("expected binding[1] closed on KeepAlive disconnect, got %d", bindings[1].closed.Load())
	}
	mu.Unlock()
}

func TestPerLegPhysicalLossIsolation(t *testing.T) {
	now := time.Now()
	ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})

	// Stream interleaved Video1 (seq 1..400), Video2 (seq 1..200), and Audio (seq 1..50)
	// with ZERO packet drops: sequences must NEVER collide across legs!
	for i := uint32(1); i <= 400; i++ {
		now = now.Add(1 * time.Millisecond)
		ctrl.OnOriginalPacketForLeg(LegVideo1, i, now)
		if i%2 == 0 {
			ctrl.OnOriginalPacketForLeg(LegVideo2, i/2, now)
		}
		if i%8 == 0 {
			ctrl.OnOriginalPacketForLeg(LegAudio, i/8, now)
		}
	}

	snap := ctrl.Snapshot()
	if snap.Physical.RawLossRate != 0 || snap.Physical.RawLost != 0 {
		t.Fatalf("interleaved clean legs must report 0%% loss, got loss=%.4f lost=%d/%d",
			snap.Physical.RawLossRate, snap.Physical.RawLost, snap.Physical.RawExpected)
	}

	// Now drop 10% ONLY on LegVideo1 while LegAudio remains 0% loss.
	for i := uint32(401); i <= 800; i++ {
		now = now.Add(1 * time.Millisecond)
		if i%10 != 0 {
			ctrl.OnOriginalPacketForLeg(LegVideo1, i, now)
		}
		if i%8 == 0 {
			ctrl.OnOriginalPacketForLeg(LegAudio, i/8, now)
		}
	}

	vLoss, _, _, vLost := ctrl.LegLossStats(LegVideo1)
	aLoss, _, _, aLost := ctrl.LegLossStats(LegAudio)
	if vLoss < 0.08 || vLost == 0 {
		t.Fatalf("expected ~10%% loss on LegVideo1, got loss=%.3f lost=%d", vLoss, vLost)
	}
	if aLoss != 0 || aLost != 0 {
		t.Fatalf("expected 0%% loss on LegAudio, got loss=%.3f lost=%d", aLoss, aLost)
	}
}

func TestGapDetector64BlockCapRetryAccounting(t *testing.T) {
	t0 := time.Now()
	gd := NewGapDetector(GapDetectorConfig{
		ReorderGrace: 4 * time.Millisecond,
		FECWaitGrace: 5 * time.Millisecond,
		MaxGapAge:    500 * time.Millisecond,
		MaxRetries:   2,
	})

	// Create 80 disjoint missing sequences spaced > 65 apart so each requires its own NACKBlock!
	// Total missing = 80 > MaxNACKBlocks (64).
	seq := uint32(1)
	gd.OnOriginalSeq(seq, t0, false, nil)
	for i := 0; i < 80; i++ {
		// Skip seq+1 (missing), arrive at seq+2, then jump by 70 via normal arrivals.
		miss := seq + 1
		arr := seq + 2
		gd.OnOriginalSeq(arr, t0, false, nil)
		_ = miss
		for s := arr + 1; s <= arr+68; s++ {
			gd.OnOriginalSeq(s, t0, false, nil)
		}
		seq = arr + 68
	}
	if gd.PendingCount() != 80 {
		t.Fatalf("expected 80 pending gaps, got %d", gd.PendingCount())
	}

	// Poll 1: MUST cap at 64 blocks and ONLY consume retries on those 64 emitted seqs!
	t1 := t0.Add(10 * time.Millisecond)
	blocks1, expired1 := gd.PollNACKs(t1, 20*time.Millisecond)
	if expired1 != 0 {
		t.Fatalf("unexpected expired=%d", expired1)
	}
	if len(blocks1) != MaxNACKBlocks {
		t.Fatalf("expected %d blocks on first poll, got %d", MaxNACKBlocks, len(blocks1))
	}
	emitted1 := ExpandNACKBlocks(blocks1)
	if len(emitted1) != MaxNACKBlocks {
		t.Fatalf("expected %d emitted seqs on first poll, got %d", MaxNACKBlocks, len(emitted1))
	}

	// Poll 2 IMMEDIATELY (1ms later, well before retryInterval=22ms!):
	// The 16 seqs that were truncated on Poll 1 MUST STILL have nackCount==0 and
	// be emitted immediately on Poll 2!
	t2 := t1.Add(1 * time.Millisecond)
	blocks2, expired2 := gd.PollNACKs(t2, 20*time.Millisecond)
	if expired2 != 0 {
		t.Fatalf("unexpected expired=%d on poll 2", expired2)
	}
	emitted2 := ExpandNACKBlocks(blocks2)
	if len(emitted2) != 16 {
		t.Fatalf("expected remaining 16 truncated seqs immediately on poll 2, got %d", len(emitted2))
	}

	// Verify the union of emitted1 and emitted2 covers all 80 distinct missing seqs with zero overlap.
	seen := make(map[uint32]bool, 80)
	for _, s := range emitted1 {
		seen[s] = true
	}
	for _, s := range emitted2 {
		if seen[s] {
			t.Fatalf("seq %d re-emitted prematurely before retryInterval!", s)
		}
		seen[s] = true
	}
	if len(seen) != 80 {
		t.Fatalf("expected 80 distinct seqs across poll1+poll2, got %d", len(seen))
	}
}

func TestHardFECGroupCapacityAndMTUBudget(t *testing.T) {
	// 1. Path-MTU configurable MaxPayloadSize enforcement.
	if _, err := NewSenderRelay(SenderConfig{
		SessionID:      1,
		Mode:           ModePhase2FECRTX,
		MaxPayloadSize: MaxPayloadSize + 1, // > 1440B hard ceiling
	}); !errors.Is(err, ErrPayloadTooLarge) {
		t.Fatalf("expected ErrPayloadTooLarge for config > 1440B, got %v", err)
	}

	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:          0x55556666,
		Mode:               ModePhase2FECRTX,
		MaxActiveFECGroups: 32,
	})
	if err != nil {
		t.Fatalf("NewReceiverRelay: %v", err)
	}
	defer rx.Close()
	if rx.MaxPayloadSize() != DefaultTunnelMaxPayloadSize {
		t.Fatalf("expected default MaxPayloadSize=%d, got %d", DefaultTunnelMaxPayloadSize, rx.MaxPayloadSize())
	}

	txDefault, err := NewSenderRelay(SenderConfig{
		SessionID:  0x55556666,
		Mode:       ModePhase2FECRTX,
		RemoteAddr: rx.LocalAddr(),
	})
	if err != nil {
		t.Fatalf("NewSenderRelay: %v", err)
	}
	defer txDefault.Close()
	if txDefault.MaxPayloadSize() != DefaultTunnelMaxPayloadSize {
		t.Fatalf("expected default MaxPayloadSize=%d, got %d", DefaultTunnelMaxPayloadSize, txDefault.MaxPayloadSize())
	}
	// Default 1360B transparently fragments 1361B (zero drops), accepts 1360B unfragmented,
	// and rejects payloads exceeding MaxIngressDatagramSize (16384B).
	if err := txDefault.Send(LegVideo1, make([]byte, DefaultTunnelMaxPayloadSize+1), false); err != nil {
		t.Fatalf("expected 1361B payload to fragment cleanly on 1360B tunnel, got %v", err)
	}
	if err := txDefault.Send(LegVideo1, make([]byte, DefaultTunnelMaxPayloadSize), false); err != nil {
		t.Fatalf("expected 1360B payload to succeed on default tunnel, got %v", err)
	}
	if err := txDefault.Send(LegVideo1, make([]byte, MaxIngressDatagramSize+1), false); !errors.Is(err, ErrPayloadTooLarge) {
		t.Fatalf("expected ErrPayloadTooLarge for %dB payload, got %v", MaxIngressDatagramSize+1, err)
	}
	if m := txDefault.Metrics(); m.FragmentedSent != 1 || m.OversizeDrops != 1 {
		t.Fatalf("unexpected fragment/oversize metrics: frag=%d drop=%d", m.FragmentedSent, m.OversizeDrops)
	}
	// IPv6 Tailscale 1340B tunnel fragments 1341B cleanly and rejects > MaxIngressDatagramSize.
	txV6, err := NewSenderRelay(SenderConfig{
		SessionID:      0x55556666,
		Mode:           ModePhase2FECRTX,
		RemoteAddr:     rx.LocalAddr(),
		MaxPayloadSize: DefaultIPv6TailscaleMaxPayloadSize,
	})
	if err != nil {
		t.Fatalf("NewSenderRelay(1340): %v", err)
	}
	defer txV6.Close()
	if err := txV6.Send(LegVideo1, make([]byte, DefaultIPv6TailscaleMaxPayloadSize+1), false); err != nil {
		t.Fatalf("expected 1341B payload to fragment cleanly on 1340B tunnel, got %v", err)
	}
	if err := txV6.Send(LegVideo1, make([]byte, MaxIngressDatagramSize+1), false); !errors.Is(err, ErrPayloadTooLarge) {
		t.Fatalf("expected ErrPayloadTooLarge for %dB on 1340B tunnel, got %v", MaxIngressDatagramSize+1, err)
	}

	// 2. Hard FEC group capacity limit (MaxActiveFECGroups=32) under a 400-group burst!
	now := time.Now()
	leg := rx.legs[LegVideo1]
	for gid := uint16(1); gid <= 400; gid++ {
		hdr := Header{
			Type:       TypeData,
			SessionID:  0x55556666,
			LegID:      LegVideo1,
			OuterSeq:   uint32(gid) * 8,
			FECGroupID: gid,
			FECIdx:     0,
			FECK:       8,
			FECM:       2,
		}
		rx.handleDataPacket(leg, hdr, []byte("burst-fec-pkt"), now, false)
		if active := rx.ActiveFECGroups(LegVideo1); active > 32 {
			t.Fatalf("FEC group table exceeded hard cap 32: got %d at gid=%d", active, gid)
		}
	}
	if evicted := rx.Metrics().FECGroupsEvicted; evicted < 368 {
		t.Fatalf("expected >= 368 evicted FEC groups, got %d", evicted)
	}
}

func TestLockSafeShutdownAndNonBlockingOnDeliver(t *testing.T) {
	// 1. Race test: StartIngressUDP concurrently with SenderRelay.Close().
	for iter := 0; iter < 20; iter++ {
		tx, err := NewSenderRelay(SenderConfig{
			SessionID: 0x77770001 + uint32(iter),
			Mode:      ModePhase1RTX,
		})
		if err != nil {
			t.Fatalf("NewSenderRelay: %v", err)
		}
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			_, _ = tx.StartIngressUDP(LegVideo1, "127.0.0.1:0")
		}()
		go func() {
			defer wg.Done()
			_ = tx.Close()
		}()
		wg.Wait()
		_ = tx.Close()
	}

	// 2. Race test: ControlServer.Serve concurrently with ControlServer.Close().
	psk := []byte("race-shutdown-psk-32-bytes!!!!!!")
	for iter := 0; iter < 20; iter++ {
		srv, err := NewControlServer("127.0.0.1:0", psk, func(req AnnounceRequest, remote net.Addr) (AnnounceResponse, error) {
			return AnnounceResponse{Accepted: true, SessionID: req.SessionID, RelayUDPPort: 5903}, nil
		})
		if err != nil {
			t.Fatalf("NewControlServer: %v", err)
		}
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			_ = srv.Serve()
		}()
		go func() {
			defer wg.Done()
			cli, _ := NewControlClient(psk)
			_, _ = cli.Announce(context.Background(), srv.Addr().String(), AnnounceRequest{
				SessionToken: "race",
				SessionID:    1,
				Ports:        RelayPorts{Video: RelayPortSpec{Port: 50002, Enabled: true}},
			})
		}()
		time.Sleep(1 * time.Millisecond)
		_ = srv.Close()
		wg.Wait()
	}

	// 3. Non-blocking OnDeliver triggering async Close() MUST NOT deadlock!
	var rxPtr atomic.Pointer[ReceiverRelay]
	readyCh := make(chan struct{})
	var closeOnce sync.Once
	closeDone := make(chan struct{})
	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:         0x88889999,
		Mode:              ModePhase1RTX,
		DeliveryQueueSize: 8,
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			closeOnce.Do(func() {
				go func() {
					<-readyCh
					_ = rxPtr.Load().Close()
					close(closeDone)
				}()
			})
		},
	})
	if err != nil {
		t.Fatalf("NewReceiverRelay: %v", err)
	}
	rxPtr.Store(rx)
	close(readyCh)
	tx, err := NewSenderRelay(SenderConfig{
		SessionID:  0x88889999,
		Mode:       ModePhase1RTX,
		RemoteAddr: rx.LocalAddr(),
	})
	if err != nil {
		t.Fatalf("NewSenderRelay: %v", err)
	}
	defer tx.Close()

	for i := 0; i < 32; i++ {
		_ = tx.Send(LegVideo1, []byte("trigger-async-teardown"), false)
	}

	select {
	case <-closeDone:
	case <-time.After(2 * time.Second):
		t.Fatal("ReceiverRelay.Close() deadlocked when triggered asynchronously from OnDeliver!")
	}
}

func TestEmptyQueueRandomLossVsQueueBuildupCongestion(t *testing.T) {
	t.Run("empty queue wireless random loss ramps FEC without congestion", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(12 * time.Millisecond)

		// Baseline clean probes (5ms OWD).
		for seq := uint32(1); seq <= 40; seq++ {
			now = now.Add(2 * time.Millisecond)
			ctrl.OnOriginalPacket(seq, now)
			if seq%5 == 0 {
				ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)
			}
		}

		// 10% random wireless loss with low queuing delay (+4ms < 10ms).
		for seq := uint32(41); seq <= 500; seq++ {
			now = now.Add(2 * time.Millisecond)
			if seq%10 == 0 {
				ctrl.OnRecoveredPacket(DeliveredFEC, 4*time.Millisecond, now)
				continue
			}
			ctrl.OnOriginalPacket(seq, now)
			if seq%10 == 1 {
				ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(9*time.Millisecond).UnixNano(), now)
			}
		}

		snap := ctrl.Snapshot()
		if snap.Physical.PhysicalOWRD >= 10*time.Millisecond {
			t.Fatalf("expected low PhysicalOWRD < 10ms, got %v", snap.Physical.PhysicalOWRD)
		}
		if snap.CurrentM < 3 {
			t.Fatalf("expected FEC ramp m>=3 under 10%% empty-queue random loss, got m=%d (rawLoss=%.3f)", snap.CurrentM, snap.Physical.RawLossRate)
		}
		if snap.Logical.CongestionSignal != CongestionNone {
			t.Fatalf("empty-queue random loss must keep CongestionNone, got %v", snap.Logical.CongestionSignal)
		}
		if snap.Logical.RecommendedBitrateScale != 1.0 {
			t.Fatalf("empty-queue random loss must NOT slash bitrate, got scale=%.2f", snap.Logical.RecommendedBitrateScale)
		}
		if snap.CongestionEvents != 0 {
			t.Fatalf("expected 0 congestion events, got %d", snap.CongestionEvents)
		}
	})

	t.Run("35ms queue with low loss does not enter active congestion", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		// Baseline 5ms OWD, 10ms RTT.
		ctrl.OnRTT(10 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)
		for seq := uint32(1); seq <= 200; seq++ {
			now = now.Add(1 * time.Millisecond)
			ctrl.OnOriginalPacket(seq, now)
		}

		// Asymmetric +35ms OWD / +35ms RTT with ~2% loss (<= 6%) -> stays below Active!
		for step := 0; step < 30; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(45 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(40*time.Millisecond).UnixNano(), now)
			for p := 0; p < 50; p++ {
				seq := uint32(201 + step*50 + p)
				if p == 0 {
					continue // 2% loss
				}
				ctrl.OnOriginalPacket(seq, now)
			}
		}

		snap := ctrl.Snapshot()
		if snap.Logical.CongestionSignal == CongestionActive {
			t.Fatalf("expected 35ms queue with 2%% loss to stay below CongestionActive, got %v (owrd=%v loss=%.3f)",
				snap.Logical.CongestionSignal, snap.Logical.CleanOWRD, snap.Physical.RawLossRate)
		}
		if snap.CongestionEvents != 0 {
			t.Fatalf("expected 0 active congestion events, got %d", snap.CongestionEvents)
		}
	})

	t.Run("35ms queue with >6% loss enters active congestion", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(10 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)

		// Establish FEC m>=2 first on low queue + 8% loss.
		for seq := uint32(1); seq <= 250; seq++ {
			now = now.Add(1 * time.Millisecond)
			if seq%12 == 0 {
				continue // ~8.3% loss
			}
			ctrl.OnOriginalPacket(seq, now)
		}
		if ctrl.CurrentM() == 0 {
			t.Fatal("expected FEC m > 0 before queue buildup")
		}

		// Now add +36ms asymmetric forward queue with ~8.3% loss -> must trigger CongestionActive!
		for step := 0; step < 30; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(46 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(41*time.Millisecond).UnixNano(), now)
			for p := 0; p < 12; p++ {
				seq := uint32(251 + step*12 + p)
				if p == 0 {
					continue // ~8.3% loss
				}
				ctrl.OnOriginalPacket(seq, now)
			}
		}

		snap := ctrl.Snapshot()
		if snap.Logical.CongestionSignal != CongestionActive {
			t.Fatalf("expected CongestionActive for 36ms queue + 8%% loss, got %v (owrd=%v loss=%.3f)",
				snap.Logical.CongestionSignal, snap.Logical.CleanOWRD, snap.Physical.RawLossRate)
		}
		if snap.CurrentM != 0 {
			t.Fatalf("expected FEC backoff m=0, got %d", snap.CurrentM)
		}
	})

	t.Run("severe >=50ms sustained queue triggers active congestion even at 0% loss", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(10 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)

		for step := 0; step < 30; step++ {
			now = now.Add(20 * time.Millisecond)
			// Asymmetric +55ms forward queue (rttDelta=55ms, ratio=1.0) with 0% loss.
			ctrl.OnRTT(65 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(60*time.Millisecond).UnixNano(), now)
		}

		snap := ctrl.Snapshot()
		if snap.Logical.CongestionSignal != CongestionActive {
			t.Fatalf("expected CongestionActive for severe 55ms queue at 0%% loss, got %v (owrd=%v)",
				snap.Logical.CongestionSignal, snap.Logical.CleanOWRD)
		}
		if snap.CongestionEvents == 0 {
			t.Fatal("expected CongestionEvents > 0")
		}
	})
	t.Run("elevated queue decays to none after 1.5s at 0% loss with owrd in 10-16ms band", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(10 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)

		// Enter CongestionElevated with +20ms OWRD (> 16ms ElevatedQueueThreshold).
		for step := 0; step < 30; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(30 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(25*time.Millisecond).UnixNano(), now)
		}
		if got := ctrl.Snapshot().Logical.CongestionSignal; got != CongestionElevated {
			t.Fatalf("expected CongestionElevated before hysteresis decay, got %v", got)
		}

		// Hold OWRD at 13ms (inside 10-16ms hysteresis band) with 0% loss for 1.0s -> stays Elevated.
		for step := 0; step < 50; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(23 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(18*time.Millisecond).UnixNano(), now)
		}
		if got := ctrl.Snapshot().Logical.CongestionSignal; got != CongestionElevated {
			t.Fatalf("expected CongestionElevated at 1.0s (< 1.5s), got %v", got)
		}

		// Continue in 10-16ms band with 0% loss past 1.5s -> decays cleanly back to CongestionNone.
		for step := 0; step < 30; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(23 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(18*time.Millisecond).UnixNano(), now)
		}
		snap := ctrl.Snapshot()
		if snap.Logical.CongestionSignal != CongestionNone {
			t.Fatalf("expected CongestionNone after >=1.5s at 0%% loss in 10-16ms band, got %v (owrd=%v action=%s)",
				snap.Logical.CongestionSignal, snap.Logical.CleanOWRD, snap.Action)
		}
	})
	t.Run("active congestion decays to none after 1.5s at 0% loss with owrd in 10-16ms band", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(10 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)

		// Enter CongestionActive with +60ms OWRD (>= 50ms SevereQueueThreshold).
		for step := 0; step < 30; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(70 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(65*time.Millisecond).UnixNano(), now)
		}
		if got := ctrl.CongestionSignal(); got != CongestionActive {
			t.Fatalf("expected CongestionActive before hysteresis decay, got %v", got)
		}

		// Settle into 13ms hysteresis band at 0% loss for >1.5s -> must not stay permanently latched Active.
		for step := 0; step < 100; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(23 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(18*time.Millisecond).UnixNano(), now)
		}
		if got := ctrl.CongestionSignal(); got != CongestionNone {
			t.Fatalf("expected CongestionActive to decay to CongestionNone in 10-16ms band at 0%% loss, got %v", got)
		}
	})
}

func TestSymmetricRouteStepDetectionVsAsymmetricCongestion(t *testing.T) {
	t.Run("symmetric +50ms RTT / +25ms OWD resets baseline without congestion", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})

		// Establish clean baseline: 5ms OWD, 10ms RTT, light 1% random loss so FEC m=1 is active.
		var seq uint32 = 1
		for i := 0; i < 200; i++ {
			now = now.Add(2 * time.Millisecond)
			if i%100 == 50 {
				seq++
				continue // 1% loss (< 2.5%)
			}
			ctrl.OnOriginalPacket(seq, now)
			seq++
			if i%10 == 0 {
				ctrl.OnRTT(10 * time.Millisecond)
				ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(5*time.Millisecond).UnixNano(), now)
			}
		}
		mBefore := ctrl.CurrentM()
		if mBefore < 1 {
			t.Fatalf("expected active FEC m>=1 before route step, got %d", mBefore)
		}

		// Simulate roaming/DERP route hop: +25ms OWD (5ms -> 30ms) and +50ms RTT (10ms -> 60ms)
		// sustained for 400ms (> 350ms) with low loss (< 2.5%).
		for step := 0; step < 22; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(60 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(30*time.Millisecond).UnixNano(), now)
			for p := 0; p < 10; p++ {
				ctrl.OnOriginalPacket(seq, now)
				seq++
			}
			if ctrl.CongestionSignal() != CongestionNone {
				t.Fatalf("step %d: symmetric route step triggered false congestion %v", step, ctrl.CongestionSignal())
			}
		}

		snap := ctrl.Snapshot()
		if snap.RouteStepResets != 1 {
			t.Fatalf("expected RouteStepResets=1 after +50ms RTT / +25ms OWD step, got %d", snap.RouteStepResets)
		}
		if snap.Logical.CongestionSignal != CongestionNone {
			t.Fatalf("expected CongestionNone after route step reset, got %v", snap.Logical.CongestionSignal)
		}
		if snap.CongestionEvents != 0 || snap.FECBackoffCount != 0 {
			t.Fatalf("expected 0 congestion events and 0 FEC backoffs, got events=%d backoffs=%d",
				snap.CongestionEvents, snap.FECBackoffCount)
		}
		if snap.Logical.CleanOWRD >= 5*time.Millisecond {
			t.Fatalf("expected CleanOWRD reset near 0ms after baseline shift, got %v", snap.Logical.CleanOWRD)
		}
		if snap.Logical.RecommendedBitrateScale != 1.0 {
			t.Fatalf("expected bitrate scale 1.0, got %.2f", snap.Logical.RecommendedBitrateScale)
		}
	})

	t.Run("symmetric +90ms RTT / +45ms OWD resets baseline cleanly", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(12 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(6*time.Millisecond).UnixNano(), now)

		for step := 0; step < 22; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(102 * time.Millisecond)                                                  // +90ms RTT
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(51*time.Millisecond).UnixNano(), now) // +45ms OWD
		}

		snap := ctrl.Snapshot()
		if snap.RouteStepResets != 1 {
			t.Fatalf("expected RouteStepResets=1 for +90ms RTT / +45ms OWD step, got %d", snap.RouteStepResets)
		}
		if snap.Logical.CongestionSignal != CongestionNone || snap.CongestionEvents != 0 {
			t.Fatalf("expected no congestion on large symmetric route step, got state=%v events=%d",
				snap.Logical.CongestionSignal, snap.CongestionEvents)
		}
	})

	t.Run("asymmetric +60ms OWD + 8% loss still triggers congestion backoff", func(t *testing.T) {
		now := time.Now()
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		ctrl.OnRTT(15 * time.Millisecond)
		ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(7*time.Millisecond).UnixNano(), now)

		var seq uint32 = 1
		// Pre-spike 5% loss to ramp FEC > 0.
		for i := 0; i < 200; i++ {
			now = now.Add(2 * time.Millisecond)
			if i%20 == 0 {
				seq++
				continue
			}
			ctrl.OnOriginalPacket(seq, now)
			seq++
		}
		if ctrl.CurrentM() == 0 {
			t.Fatal("expected FEC m > 0 before congestion spike")
		}

		// Asymmetric forward queue (+60ms OWD, +60ms RTT -> ratio=1.0) + 8% loss.
		for step := 0; step < 25; step++ {
			now = now.Add(20 * time.Millisecond)
			ctrl.OnRTT(75 * time.Millisecond)
			ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(67*time.Millisecond).UnixNano(), now)
			for p := 0; p < 12; p++ {
				if p == 0 {
					seq++
					continue // ~8.3% loss
				}
				ctrl.OnOriginalPacket(seq, now)
				seq++
			}
		}

		snap := ctrl.Snapshot()
		if snap.RouteStepResets != 0 {
			t.Fatalf("asymmetric congestion must NOT trigger route step reset, got %d", snap.RouteStepResets)
		}
		if snap.Logical.CongestionSignal != CongestionActive {
			t.Fatalf("expected CongestionActive on asymmetric +60ms OWD + 8%% loss, got %v", snap.Logical.CongestionSignal)
		}
		if snap.CurrentM != 0 || snap.FECBackoffCount == 0 {
			t.Fatalf("expected FEC backoff m->0, got m=%d backoffCount=%d", snap.CurrentM, snap.FECBackoffCount)
		}
	})
}

func TestNACKCooldownRTTClampingAndStalenessFlush(t *testing.T) {
	t.Run("GapDetector NACK cooldown clamps 1.15*RTT+8ms to [15ms, 120ms]", func(t *testing.T) {
		cases := []struct {
			name     string
			rtt      time.Duration
			wantWait time.Duration
		}{
			{name: "low RTT clamps to 15ms floor", rtt: 4 * time.Millisecond, wantWait: 15 * time.Millisecond},
			{name: "mid RTT uses 1.15x+8ms", rtt: 40 * time.Millisecond, wantWait: 54 * time.Millisecond},
			{name: "high RTT clamps to 120ms ceiling", rtt: 120 * time.Millisecond, wantWait: 120 * time.Millisecond},
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				t0 := time.Now()
				gd := NewGapDetector(GapDetectorConfig{
					ReorderGrace: 4 * time.Millisecond,
					FECWaitGrace: 4 * time.Millisecond,
					MaxGapAge:    500 * time.Millisecond,
					MaxRetries:   2,
				})
				gd.OnOriginalSeq(1, t0, false, nil)
				gd.OnOriginalSeq(3, t0, false, nil) // seq 2 missing

				// 1st NACK emitted right after 4ms reorder grace.
				t1 := t0.Add(5 * time.Millisecond)
				b1, _ := gd.PollNACKs(t1, tc.rtt)
				if got := ExpandNACKBlocks(b1); len(got) != 1 || got[0] != 2 {
					t.Fatalf("expected initial NACK [2], got %v", got)
				}

				// 1ms before cooldown expires: must NOT re-NACK!
				if bEarly, _ := gd.PollNACKs(t1.Add(tc.wantWait-time.Millisecond), tc.rtt); len(bEarly) != 0 {
					t.Fatalf("re-NACKed early at %v before cooldown %v: %v", tc.wantWait-time.Millisecond, tc.wantWait, bEarly)
				}

				// Exactly at cooldown: 2nd NACK MUST fire!
				b2, _ := gd.PollNACKs(t1.Add(tc.wantWait), tc.rtt)
				if got := ExpandNACKBlocks(b2); len(got) != 1 || got[0] != 2 {
					t.Fatalf("expected 2nd NACK [2] at cooldown %v, got %v", tc.wantWait, got)
				}
			})
		}
	})

	t.Run("SenderRelay frame-boundary staleness flush normal and congested", func(t *testing.T) {
		sink, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		defer sink.Close()

		tx, err := NewSenderRelay(SenderConfig{
			SessionID:         0x42424242,
			Mode:              ModePhase2FECRTX,
			RemoteAddr:        sink.LocalAddr().(*net.UDPAddr),
			PartialFlushDelay: time.Hour, // keep partial FEC group open under test control
		})
		if err != nil {
			t.Fatal(err)
		}
		defer tx.Close()

		// Enable FEC m=2 via remote telemetry (uncongested, 5% random loss).
		t0 := time.Now()
		tx.rctl.ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 50,
			CongestionState: uint8(CongestionNone),
		}, t0)
		if tx.rctl.CurrentM() < 2 {
			t.Fatalf("expected m>=2, got %d", tx.rctl.CurrentM())
		}

		// 1. Mid-frame stall past normal 250ms threshold reaching FlagFrameEnd:
		// Must drop stale partial FEC group (0 parity emitted) and drop stale RTX entries!
		if err := tx.sendPacketAt(LegVideo1, []byte("stale-pframe-1"), false, false, t0); err != nil {
			t.Fatal(err)
		}
		if err := tx.sendPacketAt(LegVideo1, []byte("stale-pframe-2"), false, false, t0.Add(2*time.Millisecond)); err != nil {
			t.Fatal(err)
		}
		// Stall 260ms (> 250ms normal threshold) before frame boundary arrives.
		tStall := t0.Add(260 * time.Millisecond)
		if err := tx.sendPacketAt(LegVideo1, []byte("stale-pframe-end"), false, true, tStall); err != nil {
			t.Fatal(err)
		}
		m1 := tx.Metrics()
		if m1.StalenessFlushes != 1 {
			t.Fatalf("expected StalenessFlushes=1 after 260ms mid-frame stall, got %d", m1.StalenessFlushes)
		}
		if m1.ParitySent != 0 {
			t.Fatalf("expected 0 parity packets flushed for stalled 260ms partial FEC group, got %d", m1.ParitySent)
		}
		if _, _, ok := tx.legs[LegVideo1].rtxBuf.LookupForRTX(1, tStall, 15*time.Millisecond); ok {
			t.Fatal("stale pre-boundary seq 1 should have been dropped from RTXBuffer")
		}

		// 2. Under CongestionActive (180ms threshold): stall of 190ms at frame boundary
		// drops pre-boundary RTX entries from tStall while preserving fresh post-stall seq!
		tx.rctl.ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 80,
			CongestionState: uint8(CongestionActive),
		}, tStall)
		tCong := tStall.Add(190 * time.Millisecond) // > 180ms congested threshold, < 250ms normal
		if err := tx.sendPacketAt(LegVideo1, []byte("fresh-frame-start"), false, false, tCong); err != nil {
			t.Fatal(err)
		}
		m2 := tx.Metrics()
		if m2.StalenessFlushes != 2 {
			t.Fatalf("expected StalenessFlushes=2 after 190ms congested boundary stall, got %d", m2.StalenessFlushes)
		}
		if _, _, ok := tx.legs[LegVideo1].rtxBuf.LookupForRTX(3, tCong, 15*time.Millisecond); ok {
			t.Fatal("stale pre-boundary seq 3 (190ms old under congestion) must be dropped from RTXBuffer")
		}
		if _, _, ok := tx.legs[LegVideo1].rtxBuf.LookupForRTX(4, tCong.Add(5*time.Millisecond), 15*time.Millisecond); !ok {
			t.Fatal("fresh post-stall seq 4 must remain available in RTXBuffer")
		}
	})
}

func TestFragmentationAndReassemblyUnderLoss(t *testing.T) {
	const sessionID = uint32(0xF8A61360)
	sizes := []int{1400, 1460, 2800, 8000}

	// Build expected payloads: 20 rounds mixing unfragmented (500B) and oversized
	// (1400B, 1460B, 2800B, 8000B) packets to test homogeneous FEC group separation,
	// FEC shard recovery, RTX shard recovery, zero duplicates, and zero oversize drops.
	expected := make(map[string]struct{})
	var ordered [][]byte
	makePayload := func(id int, size int) []byte {
		p := make([]byte, size)
		// Keep byte 1 < 192 so payloads aren't misclassified as RTCP.
		p[0] = 0x80
		p[1] = 0x60
		p[2] = byte(id >> 8)
		p[3] = byte(id)
		for i := 4; i < size; i++ {
			p[i] = byte((id*31 + i*17) & 0xff)
		}
		return p
	}
	seqID := 0
	for round := 0; round < 20; round++ {
		seqID++
		small := makePayload(seqID, 500)
		ordered = append(ordered, small)
		expected[string(small)] = struct{}{}
		for _, sz := range sizes {
			seqID++
			big := makePayload(seqID, sz)
			ordered = append(ordered, big)
			expected[string(big)] = struct{}{}
		}
	}

	// 10% random forward loss proxy (deterministic PRNG) with 1ms latency.
	fwdConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer fwdConn.Close()
	revConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer revConn.Close()

	var (
		mu         sync.Mutex
		delivered  = make(map[string]int)
		duplicates int
	)
	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		SenderAddr:     revConn.LocalAddr().(*net.UDPAddr),
		MaxPayloadSize: DefaultTunnelMaxPayloadSize,
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			if leg != LegVideo1 || isRTCP {
				return
			}
			key := string(payload)
			mu.Lock()
			delivered[key]++
			if delivered[key] > 1 {
				duplicates++
			}
			mu.Unlock()
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer rx.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		RemoteAddr:     fwdConn.LocalAddr().(*net.UDPAddr),
		MaxPayloadSize: DefaultTunnelMaxPayloadSize,
		NominalK:       8,
		MaxM:           4,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Close()

	// Seed RCTL with 10% physical loss so FEC starts active alongside RTX.
	tx.RCTL().ApplyRemoteTelemetry(TelemetryReport{
		RawLossPermille: 100,
		CongestionState: uint8(CongestionNone),
	}, time.Now())

	// Forward loop: 10% deterministic drop on outer data packets (keep reverse control clean
	// so RTX completes reliably inside the test window).
	stopProxy := make(chan struct{})
	var proxyWg sync.WaitGroup
	proxyWg.Add(2)
	go func() {
		defer proxyWg.Done()
		buf := make([]byte, 2048)
		rng := uint32(0x12345678)
		for {
			select {
			case <-stopProxy:
				return
			default:
			}
			_ = fwdConn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
			n, _, err := fwdConn.ReadFromUDP(buf)
			if err != nil {
				continue
			}
			rng = rng*1664525 + 1013904223
			if h, _, perr := ParsePacket(buf[:n]); perr == nil && h.Type == TypeData && (rng%10 == 0) {
				continue
			}
			_, _ = revConn.WriteToUDP(buf[:n], rx.LocalAddr())
		}
	}()
	go func() {
		defer proxyWg.Done()
		buf := make([]byte, 2048)
		for {
			select {
			case <-stopProxy:
				return
			default:
			}
			_ = revConn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
			n, _, err := revConn.ReadFromUDP(buf)
			if err != nil {
				continue
			}
			_, _ = fwdConn.WriteToUDP(buf[:n], tx.LocalAddr())
		}
	}()
	defer func() {
		close(stopProxy)
		proxyWg.Wait()
	}()

	for i, pkt := range ordered {
		frameEnd := (i+1)%5 == 0
		if err := tx.Send(LegVideo1, pkt, frameEnd); err != nil {
			t.Fatalf("Send pkt %d (len=%d): %v", i, len(pkt), err)
		}
		time.Sleep(1 * time.Millisecond)
	}
	tx.FlushAll()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		got := len(delivered)
		mu.Unlock()
		if got == len(expected) {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	rx.Drain()

	mu.Lock()
	defer mu.Unlock()
	if duplicates != 0 {
		t.Fatalf("expected 0 duplicate deliveries, got %d", duplicates)
	}
	if len(delivered) != len(expected) {
		t.Fatalf("expected %d/%d bit-exact reassembled payloads under 10%% loss, got %d", len(expected), len(expected), len(delivered))
	}
	for k := range expected {
		if delivered[k] != 1 {
			t.Fatalf("payload (len=%d) delivered %d times, want 1", len(k), delivered[k])
		}
	}

	txM := tx.Metrics()
	if txM.OversizeDrops != 0 {
		t.Fatalf("expected 0 oversize drops, got %d", txM.OversizeDrops)
	}
	if txM.FragmentedSent != 20*uint64(len(sizes)) {
		t.Fatalf("expected FragmentedSent=%d, got %d", 20*len(sizes), txM.FragmentedSent)
	}

	// Verify bounded per-leg reassembly table evicts oldest entry past maxReassemblyMsgs (256).
	now := time.Now()
	leg := rx.legs[LegVideo1]
	for msgID := uint16(1); msgID <= maxReassemblyMsgs+40; msgID++ {
		shard := AppendFragmentHeader(nil, msgID, 0, 2)
		shard = append(shard, []byte("half")...)
		_, _ = rx.routeOrReassemble(leg, pendingDelivery{
			seq:        uint32(msgID),
			payload:    shard,
			fragmented: true,
		}, now)
	}
	leg.mu.Lock()
	fragLen := len(leg.fragMap)
	leg.mu.Unlock()
	if fragLen > maxReassemblyMsgs {
		t.Fatalf("reassembly table exceeded cap %d: got %d", maxReassemblyMsgs, fragLen)
	}
}

func TestAttachLocalLegUDPJumboDatagram(t *testing.T) {
	const sessionID = uint32(0x1234ABCD)
	gotCh := make(chan []byte, 1)

	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		MaxPayloadSize: DefaultTunnelMaxPayloadSize,
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			if leg == LegVideo1 {
				gotCh <- payload
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer rx.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		RemoteAddr:     rx.LocalAddr(),
		MaxPayloadSize: DefaultTunnelMaxPayloadSize,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Close()

	ingressAddr, err := tx.StartIngressUDP(LegVideo1, "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	cli, err := net.DialUDP("udp", nil, ingressAddr)
	if err != nil {
		t.Fatal(err)
	}
	defer cli.Close()

	jumbo := make([]byte, 8000)
	jumbo[0] = 0x80
	jumbo[1] = 0x60
	for i := 2; i < len(jumbo); i++ {
		jumbo[i] = byte(i * 13)
	}
	if _, err := cli.Write(jumbo); err != nil {
		t.Fatal(err)
	}

	select {
	case got := <-gotCh:
		if !bytes.Equal(got, jumbo) {
			t.Fatalf("jumbo ingress datagram mismatch: got len=%d want len=%d", len(got), len(jumbo))
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for reassembled 8000B ingress UDP datagram")
	}
	if m := tx.Metrics(); m.FragmentedSent != 1 || m.OversizeDrops != 0 {
		t.Fatalf("unexpected metrics: frag=%d drop=%d", m.FragmentedSent, m.OversizeDrops)
	}
}

func TestSenderRelayWriteErrorPreservesFECSeqMappingAndClearsPartialFragments(t *testing.T) {
	t.Run("single shard ENOBUFS preserves OuterSeq == baseSeq + FECIdx and FEC recovers", func(t *testing.T) {
		const sessionID = uint32(0xCAFE0103)

		var (
			mu        sync.Mutex
			delivered = make(map[string]int)
		)
		rx, err := NewReceiverRelay(ReceiverConfig{
			SessionID: sessionID,
			Mode:      ModePhase2FECRTX,
			OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
				if leg != LegVideo1 || isRTCP {
					return
				}
				mu.Lock()
				delivered[string(payload)]++
				mu.Unlock()
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		defer rx.Close()

		// Proxy between tx and rx: verifies OuterSeq == baseSeq + FECIdx for every
		// data packet in the FEC group, drops FECIdx == 2, and drops NACKs so recovery
		// must come purely from RS-FEC.
		proxyConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer proxyConn.Close()

		tx, err := NewSenderRelay(SenderConfig{
			SessionID:         sessionID,
			Mode:              ModePhase2FECRTX,
			ListenAddr:        "127.0.0.1:0",
			RemoteAddr:        proxyConn.LocalAddr().(*net.UDPAddr),
			NominalK:          4,
			MaxM:              2,
			PartialFlushDelay: 200 * time.Millisecond,
		})
		if err != nil {
			t.Fatal(err)
		}
		defer tx.Close()

		// Force FEC active (m=2).
		tx.RCTL().ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 45,
			CongestionState: uint8(CongestionNone),
		}, time.Now())

		var (
			seenMu       sync.Mutex
			dataHdrs     []Header
			parityBaseSq uint32
			sawParity    bool
			droppedIdx2  atomic.Int32
		)
		stopProxy := make(chan struct{})
		var proxyWg sync.WaitGroup
		proxyWg.Add(1)
		go func() {
			defer proxyWg.Done()
			buf := make([]byte, 2048)
			for {
				select {
				case <-stopProxy:
					return
				default:
				}
				_ = proxyConn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
				n, from, rerr := proxyConn.ReadFromUDP(buf)
				if rerr != nil {
					continue
				}
				if from.Port == rx.LocalAddr().Port {
					// Drop NACKs so recovery must come from RS-FEC.
					if h, _, perr := ParsePacket(buf[:n]); perr == nil && h.Type == TypeNACK {
						continue
					}
					_, _ = proxyConn.WriteToUDP(buf[:n], tx.LocalAddr())
					continue
				}
				if h, _, perr := ParsePacket(buf[:n]); perr == nil {
					if h.Type == TypeData && h.FECM > 0 {
						seenMu.Lock()
						dataHdrs = append(dataHdrs, h)
						seenMu.Unlock()
						if h.FECIdx == 2 {
							droppedIdx2.Add(1)
							continue
						}
					} else if h.Type == TypeFECParity {
						seenMu.Lock()
						if !sawParity {
							parityBaseSq = h.OuterSeq
							sawParity = true
						}
						seenMu.Unlock()
					}
				}
				_, _ = proxyConn.WriteToUDP(buf[:n], rx.LocalAddr())
			}
		}()
		defer func() {
			close(stopProxy)
			proxyWg.Wait()
		}()

		// Inject a single transient ENOBUFS on the 3rd data write (after FECIdx 0 and 1 succeed).
		var writeAttempt atomic.Int32
		tx.setWriteToRemoteHook(func(wire []byte, remote netip.AddrPort) (int, error) {
			if len(wire) >= HeaderSize && PacketType(wire[3]) == TypeData && writeAttempt.Add(1) == 3 {
				return 0, syscall.ENOBUFS
			}
			return tx.conn.WriteToUDPAddrPort(wire, remote)
		})

		pkts := [][]byte{
			[]byte("video-shard-0000"),
			[]byte("video-shard-0001"),
			[]byte("video-shard-0002"),
			[]byte("video-shard-0003"),
		}
		if err := tx.Send(LegVideo1, pkts[0], false); err != nil {
			t.Fatalf("Send(0): %v", err)
		}
		if err := tx.Send(LegVideo1, pkts[1], false); err != nil {
			t.Fatalf("Send(1): %v", err)
		}
		if err := tx.Send(LegVideo1, []byte("dropped-enobufs"), false); !errors.Is(err, syscall.ENOBUFS) {
			t.Fatalf("expected ENOBUFS on 3rd write, got %v", err)
		}
		if err := tx.Send(LegVideo1, pkts[2], false); err != nil {
			t.Fatalf("Send(2): %v", err)
		}
		if err := tx.Send(LegVideo1, pkts[3], true); err != nil {
			t.Fatalf("Send(3): %v", err)
		}

		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			mu.Lock()
			got := len(delivered)
			mu.Unlock()
			if got == len(pkts) {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		rx.Drain()

		seenMu.Lock()
		if !sawParity {
			seenMu.Unlock()
			t.Fatal("expected TypeFECParity to be sent for the group")
		}
		if len(dataHdrs) != 4 {
			seenMu.Unlock()
			t.Fatalf("expected 4 TypeData packets in FEC group, got %d", len(dataHdrs))
		}
		for _, h := range dataHdrs {
			wantSeq := parityBaseSq + uint32(h.FECIdx)
			if h.OuterSeq != wantSeq {
				seenMu.Unlock()
				t.Fatalf("FECIdx=%d has OuterSeq=%d, want baseSeq(%d)+FECIdx=%d", h.FECIdx, h.OuterSeq, parityBaseSq, wantSeq)
			}
		}
		seenMu.Unlock()

		if droppedIdx2.Load() != 1 {
			t.Fatalf("expected 1 dropped shard (FECIdx=2), got %d", droppedIdx2.Load())
		}
		mu.Lock()
		for i, p := range pkts {
			if delivered[string(p)] != 1 {
				mu.Unlock()
				t.Fatalf("packet %d (%q) delivered %d times, want 1", i, p, delivered[string(p)])
			}
		}
		mu.Unlock()
		if rm := rx.Metrics(); rm.FECRecovered < 1 {
			t.Fatalf("expected FECRecovered >= 1, got %d", rm.FECRecovered)
		}
	})

	t.Run("fragmented write error clears incomplete FEC group", func(t *testing.T) {
		const sessionID = uint32(0xCAFE0104)
		rx, err := NewReceiverRelay(ReceiverConfig{
			SessionID:      sessionID,
			Mode:           ModePhase2FECRTX,
			MaxPayloadSize: MinTunnelMaxPayloadSize,
		})
		if err != nil {
			t.Fatal(err)
		}
		defer rx.Close()

		tx, err := NewSenderRelay(SenderConfig{
			SessionID:         sessionID,
			Mode:              ModePhase2FECRTX,
			ListenAddr:        "127.0.0.1:0",
			RemoteAddr:        rx.LocalAddr(),
			MaxPayloadSize:    MinTunnelMaxPayloadSize,
			NominalK:          4,
			MaxM:              2,
			PartialFlushDelay: 500 * time.Millisecond,
		})
		if err != nil {
			t.Fatal(err)
		}
		defer tx.Close()

		tx.RCTL().ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 45,
			CongestionState: uint8(CongestionNone),
		}, time.Now())

		// Let fragment 0 succeed, fail fragment 1 with ENOBUFS.
		var attempts atomic.Int32
		tx.setWriteToRemoteHook(func(wire []byte, remote netip.AddrPort) (int, error) {
			if len(wire) >= HeaderSize && PacketType(wire[3]) == TypeData && attempts.Add(1) == 2 {
				return 0, syscall.ENOBUFS
			}
			return tx.conn.WriteToUDPAddrPort(wire, remote)
		})

		leg := tx.legs[LegVideo1]
		leg.mu.Lock()
		groupBefore := leg.groupID
		leg.mu.Unlock()

		big := bytes.Repeat([]byte{0xAB}, MinTunnelMaxPayloadSize+200)
		if err := tx.Send(LegVideo1, big, true); !errors.Is(err, syscall.ENOBUFS) {
			t.Fatalf("expected ENOBUFS on 2nd fragment, got %v", err)
		}

		leg.mu.Lock()
		bufLen := len(leg.groupBuf)
		groupAfter := leg.groupID
		seqAfterFail := leg.nextSeq
		leg.mu.Unlock()

		if bufLen != 0 {
			t.Fatalf("expected incomplete groupBuf cleared after fragmented write error, got len=%d", bufLen)
		}
		if groupAfter != groupBefore+1 {
			t.Fatalf("expected groupID incremented from %d to %d after clearGroupLocked, got %d", groupBefore, groupBefore+1, groupAfter)
		}

		// Subsequent packet must start a clean group with baseSeq == seqAfterFail and FECIdx == 0.
		if err := tx.Send(LegVideo1, []byte("next-clean-pkt"), false); err != nil {
			t.Fatalf("Send(next-clean-pkt): %v", err)
		}
		leg.mu.Lock()
		gotBase := leg.groupBaseSeq
		gotLen := len(leg.groupBuf)
		leg.mu.Unlock()
		if gotLen != 1 || gotBase != seqAfterFail {
			t.Fatalf("unexpected fresh group state after recovery: len=%d baseSeq=%d want len=1 baseSeq=%d", gotLen, gotBase, seqAfterFail)
		}
	})
}

func TestReceiverRelayConcurrentDrainAndCloseNoPanic(t *testing.T) {
	for i := 0; i < 20; i++ {
		rx, err := NewReceiverRelay(ReceiverConfig{
			SessionID: uint32(0xBEEF0000 + i),
			Mode:      ModePhase2FECRTX,
		})
		if err != nil {
			t.Fatal(err)
		}
		var wg sync.WaitGroup
		wg.Add(3)
		go func() {
			defer wg.Done()
			rx.Drain()
		}()
		go func() {
			defer wg.Done()
			rx.Drain()
		}()
		go func() {
			defer wg.Done()
			_ = rx.Close()
		}()
		wg.Wait()
	}
}

func TestRouteStepDirect10msToDERP130msNoFalseCongestion(t *testing.T) {
	t.Run("LastRTT + OnRTT before OnPhysicalTimingProbe avoids CongestionActive on 10ms->130ms jump", func(t *testing.T) {
		cfg := RCTLConfig{RouteStepSustain: 350 * time.Millisecond}
		senderRCTL := NewDualLayerRCTL(cfg)
		recvRCTL := NewDualLayerRCTL(cfg)

		now := time.Unix(2000, 0)

		// Phase 1: Direct LAN/P2P baseline (RTT=10ms, forward OWD=5ms) for 500ms.
		for i := 0; i < 10; i++ {
			senderRCTL.OnRTT(10 * time.Millisecond)
			pingRTTUS := uint32(senderRCTL.LastRTT().Microseconds())
			if pingRTTUS != 10_000 {
				t.Fatalf("baseline LastRTT = %d us, want 10000", pingRTTUS)
			}
			sendNS := now.UnixNano()
			recvNS := sendNS + int64(5*time.Millisecond)
			recvRCTL.OnRTT(time.Duration(pingRTTUS) * time.Microsecond)
			recvRCTL.OnPhysicalTimingProbe(sendNS, recvNS, now)
			if recvRCTL.CongestionSignal() != CongestionNone {
				t.Fatalf("baseline iter %d: got congestion %v, want CongestionNone", i, recvRCTL.CongestionSignal())
			}
			now = now.Add(50 * time.Millisecond)
		}

		// Phase 2: Sudden symmetric route switch to DERP (RTT=130ms, forward OWD=65ms, +60ms OWD / +120ms RTT).
		// Sender sees raw 130ms RTT on Pong; EWMA RTT() lags far behind (~25ms), while LastRTT() jumps immediately to 130ms.
		senderRCTL.OnRTT(130 * time.Millisecond)
		if got := senderRCTL.LastRTT(); got != 130*time.Millisecond {
			t.Fatalf("sender LastRTT() = %v, want 130ms", got)
		}
		if ewma := senderRCTL.RTT(); ewma >= 35*time.Millisecond {
			t.Fatalf("expected EWMA RTT() to lag well below 35ms after single jump, got %v", ewma)
		}

		for i := 0; i < 12; i++ {
			senderRCTL.OnRTT(130 * time.Millisecond)
			pingRTTUS := uint32(senderRCTL.LastRTT().Microseconds())
			sendNS := now.UnixNano()
			recvNS := sendNS + int64(65*time.Millisecond)

			// Receiver processes ControlPing: OnRTT FIRST, then OnPhysicalTimingProbe.
			if pingRTTUS > 0 {
				recvRCTL.OnRTT(time.Duration(pingRTTUS) * time.Microsecond)
			}
			recvRCTL.OnPhysicalTimingProbe(sendNS, recvNS, now)

			if recvRCTL.CongestionSignal() == CongestionActive {
				t.Fatalf("iter %d: false CongestionActive during symmetric Direct(10ms)->DERP(130ms) route step", i)
			}
			now = now.Add(50 * time.Millisecond)
		}

		snap := recvRCTL.Snapshot()
		if snap.RouteStepResets < 1 {
			t.Fatalf("expected RouteStepResets >= 1 after sustained 10ms->130ms jump, got %d", snap.RouteStepResets)
		}
		if snap.Logical.CongestionSignal != CongestionNone || recvRCTL.CongestionSignal() != CongestionNone {
			t.Fatalf("expected CongestionNone after route-step baseline reset, got snap=%v atomic=%v", snap.Logical.CongestionSignal, recvRCTL.CongestionSignal())
		}
		if snap.CongestionEvents != 0 {
			t.Fatalf("expected 0 CongestionEvents during symmetric route step, got %d", snap.CongestionEvents)
		}
	})

	t.Run("evaluateRouteStepLocked resets pre-existing CongestionElevated to CongestionNone", func(t *testing.T) {
		cfg := RCTLConfig{
			RouteStepSustain: 350 * time.Millisecond,
			ElevatedSustain:  100 * time.Millisecond,
			ActiveSustain:    600 * time.Millisecond,
		}
		rctl := NewDualLayerRCTL(cfg)
		now := time.Unix(3000, 0)

		// Establish 10ms baseline.
		for i := 0; i < 4; i++ {
			rctl.OnRTT(10 * time.Millisecond)
			rctl.OnPhysicalTimingProbe(now.UnixNano(), now.UnixNano()+int64(5*time.Millisecond), now)
			now = now.Add(50 * time.Millisecond)
		}

		// Simulate probes arriving with +60ms OWD BEFORE sender's new RTT arrives,
		// briefly elevating congestion state to CongestionElevated without hitting ActiveSustain.
		for i := 0; i < 6 && rctl.CongestionSignal() != CongestionElevated; i++ {
			rctl.OnPhysicalTimingProbe(now.UnixNano(), now.UnixNano()+int64(65*time.Millisecond), now)
			now = now.Add(50 * time.Millisecond)
		}
		if rctl.CongestionSignal() != CongestionElevated {
			t.Fatalf("expected pre-reset CongestionElevated, got %v", rctl.CongestionSignal())
		}

		// Now symmetric 130ms RTT arrives and sustains past RouteStepSustain (350ms).
		for i := 0; i < 10; i++ {
			rctl.OnRTT(130 * time.Millisecond)
			rctl.OnPhysicalTimingProbe(now.UnixNano(), now.UnixNano()+int64(65*time.Millisecond), now)
			if rctl.CongestionSignal() == CongestionActive {
				t.Fatalf("iter %d: unexpected CongestionActive during route-step reset", i)
			}
			now = now.Add(50 * time.Millisecond)
		}

		snap := rctl.Snapshot()
		if snap.RouteStepResets != 1 {
			t.Fatalf("expected RouteStepResets == 1, got %d", snap.RouteStepResets)
		}
		if snap.Logical.CongestionSignal != CongestionNone || rctl.CongestionSignal() != CongestionNone {
			t.Fatalf("expected CongestionNone after route-step reset cleared CongestionElevated, got snap=%v atomic=%v", snap.Logical.CongestionSignal, rctl.CongestionSignal())
		}
	})
}

func TestNACKCooldownExceedsOneRTTAndRTXRateCap(t *testing.T) {
	// 1. Verify nackCooldown(rtt) >= rtt for every RTT in [1ms..120ms] (especially 16..92ms)
	// and sender rtxPacing(rtt) is strictly below nackCooldown(rtt).
	for ms := 1; ms <= 150; ms++ {
		rtt := time.Duration(ms) * time.Millisecond
		cd := nackCooldown(rtt)
		pacing := rtxPacing(rtt)
		if rtt <= MaxNACKCooldown && cd < rtt {
			t.Fatalf("rtt=%v: nackCooldown=%v < 1 RTT (would cause double RTX)", rtt, cd)
		}
		if pacing >= cd {
			t.Fatalf("rtt=%v: sender rtxPacing=%v >= receiver nackCooldown=%v", rtt, pacing, cd)
		}
		if cd < MinNACKCooldown || cd > MaxNACKCooldown {
			t.Fatalf("rtt=%v: nackCooldown=%v outside [%v, %v]", rtt, cd, MinNACKCooldown, MaxNACKCooldown)
		}
		if pacing < MinRTXPacing || pacing > MaxRTXPacing {
			t.Fatalf("rtt=%v: rtxPacing=%v outside [%v, %v]", rtt, pacing, MinRTXPacing, MaxRTXPacing)
		}
	}

	// Verify RTXBuffer.LookupForRTXInto honors clamp(0.9*rtt, 10ms, 100ms).
	t0 := time.Now()
	buf := NewRTXBuffer(RTXBufferConfig{Capacity: 16, MaxAge: 500 * time.Millisecond, MaxRetries: 2})
	buf.Store(Header{Type: TypeData, OuterSeq: 100, LegID: LegVideo1}, []byte("payload-100"), t0)
	if _, _, ok := buf.LookupForRTX(100, t0.Add(5*time.Millisecond), 50*time.Millisecond); !ok {
		t.Fatal("1st RTX must succeed")
	}
	// At RTT=50ms, pacing=45ms: +44ms must be blocked, +45ms must succeed.
	if _, _, ok := buf.LookupForRTX(100, t0.Add(49*time.Millisecond), 50*time.Millisecond); ok {
		t.Fatal("expected 2nd RTX at +44ms (< 0.9*50ms=45ms) to be rate-limited")
	}
	if _, _, ok := buf.LookupForRTX(100, t0.Add(50*time.Millisecond), 50*time.Millisecond); !ok {
		t.Fatal("expected 2nd RTX at +45ms to succeed")
	}

	// 2. Verify SenderRelay per-10ms RTX rate cap under a 60-packet NACK storm.
	const sessionID = uint32(0x1122AA33)
	peerConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer peerConn.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:  sessionID,
		Mode:       ModePhase1RTX,
		ListenAddr: "127.0.0.1:0",
		RemoteAddr: peerConn.LocalAddr().(*net.UDPAddr),
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Close()

	// Send 60 packets of 1200B each so they populate RTXBuffer (seq 1..60).
	pkt := bytes.Repeat([]byte{0x42}, 1200)
	for i := 0; i < 60; i++ {
		if err := tx.Send(LegVideo1, pkt, false); err != nil {
			t.Fatalf("Send(%d): %v", i, err)
		}
	}
	// Drain initial data packets on peerConn.
	_ = peerConn.SetReadDeadline(time.Now().Add(80 * time.Millisecond))
	drainBuf := make([]byte, 2048)
	for {
		if _, _, rerr := peerConn.ReadFromUDP(drainBuf); rerr != nil {
			break
		}
	}

	// Blast a single NACK requesting all 60 seqs (1..60) in one 10ms window.
	seqs := make([]uint32, 60)
	for i := range seqs {
		seqs[i] = uint32(i + 1)
	}
	nackBody := AppendNACKPayload(nil, PackNACKBlocks(seqs))
	nackWire, err := AppendPacket(nil, Header{
		Type:      TypeNACK,
		SessionID: sessionID,
		LegID:     LegVideo1,
	}, nackBody)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := peerConn.WriteToUDP(nackWire, tx.LocalAddr()); err != nil {
		t.Fatal(err)
	}

	// Wait briefly for recvLoop to process the NACK storm.
	deadline := time.Now().Add(200 * time.Millisecond)
	for tx.Metrics().NACKsReceived == 0 && time.Now().Before(deadline) {
		time.Sleep(2 * time.Millisecond)
	}
	time.Sleep(5 * time.Millisecond)

	rtxAfterBurst := tx.Metrics().RTXSent
	if rtxAfterBurst == 0 || rtxAfterBurst > rtxBudgetMaxPkts {
		t.Fatalf("expected 1 <= RTXSent <= %d during single 10ms NACK storm, got %d", rtxBudgetMaxPkts, rtxAfterBurst)
	}
	if tx.rtxBudgetDrops.Load() == 0 {
		t.Fatal("expected rtxBudgetDrops > 0 for 60-packet NACK storm")
	}

	// After the 10ms budget window resets, a follow-up NACK for seq 60 (which was
	// skipped without burning its rtxCount) MUST still be retransmitted!
	time.Sleep(15 * time.Millisecond)
	nack60Body := AppendNACKPayload(nil, PackNACKBlocks([]uint32{60}))
	nack60Wire, _ := AppendPacket(nil, Header{
		Type:      TypeNACK,
		SessionID: sessionID,
		LegID:     LegVideo1,
	}, nack60Body)
	if _, err := peerConn.WriteToUDP(nack60Wire, tx.LocalAddr()); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(200 * time.Millisecond)
	for tx.Metrics().RTXSent <= rtxAfterBurst && time.Now().Before(deadline) {
		time.Sleep(2 * time.Millisecond)
	}
	if tx.Metrics().RTXSent <= rtxAfterBurst {
		t.Fatalf("expected seq 60 to retransmit in next 10ms window, RTXSent stayed %d", tx.Metrics().RTXSent)
	}
}

func TestAudioStaggered10msDuplication(t *testing.T) {
	const sessionID = uint32(0xA0D10D09)
	sink, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer sink.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		ListenAddr:     "127.0.0.1:0",
		RemoteAddr:     sink.LocalAddr().(*net.UDPAddr),
		AudioDupAlways: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Close()

	payload := []byte("opus-audio-frame-20ms-stagger-test")
	sentAt := time.Now()
	if err := tx.SendPacket(LegAudio, payload, false, false); err != nil {
		t.Fatalf("SendPacket(LegAudio): %v", err)
	}

	var origTime, dupTime time.Time
	var origSeq, dupSeq uint32
	buf := make([]byte, 2048)
	_ = sink.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	for origTime.IsZero() || dupTime.IsZero() {
		n, _, rerr := sink.ReadFromUDP(buf)
		if rerr != nil {
			t.Fatalf("timed out waiting for original(%v) and dup(%v) audio packets: %v", !origTime.IsZero(), !dupTime.IsZero(), rerr)
		}
		h, p, perr := ParsePacket(buf[:n])
		if perr != nil || h.Type != TypeData || h.LegID != LegAudio {
			continue
		}
		if !bytes.Equal(p, payload) {
			t.Fatalf("audio payload mismatch: got %q", p)
		}
		if h.Flags&FlagDuplicate == 0 {
			origTime = time.Now()
			origSeq = h.OuterSeq
		} else {
			dupTime = time.Now()
			dupSeq = h.OuterSeq
		}
	}

	if origSeq != dupSeq {
		t.Fatalf("original seq=%d != dup seq=%d", origSeq, dupSeq)
	}
	if origTime.Sub(sentAt) > 20*time.Millisecond {
		t.Fatalf("original audio packet should ship immediately at 0ms, took %v", origTime.Sub(sentAt))
	}
	stagger := dupTime.Sub(origTime)
	if stagger < 6*time.Millisecond || stagger > 80*time.Millisecond {
		t.Fatalf("expected audio duplicate staggered by ~10ms (in [6ms, 80ms]), got %v", stagger)
	}
	if tx.Metrics().AudioDupSent != 1 {
		t.Fatalf("expected AudioDupSent=1, got %d", tx.Metrics().AudioDupSent)
	}
}

func TestSenderEMSGSIZEAutoDownshift(t *testing.T) {
	const sessionID = uint32(0xE056512E)
	deliveredCh := make(chan []byte, 4)

	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID: sessionID,
		Mode:      ModePhase2FECRTX,
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			if leg == LegVideo1 {
				cp := make([]byte, len(payload))
				copy(cp, payload)
				deliveredCh <- cp
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer rx.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		ListenAddr:     "127.0.0.1:0",
		RemoteAddr:     rx.LocalAddr(),
		MaxPayloadSize: 1360,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Close()

	// Simulate a path that rejects any outer wire datagram > HeaderSize + 1260B with EMSGSIZE.
	const wireLimit = HeaderSize + 1260
	tx.setWriteToRemoteHook(func(wire []byte, remote netip.AddrPort) (int, error) {
		if len(wire) > wireLimit {
			return 0, syscall.EMSGSIZE
		}
		return tx.conn.WriteToUDPAddrPort(wire, remote)
	})

	pkt := make([]byte, 1360)
	pkt[0] = 0x80
	pkt[1] = 0x60
	for i := 2; i < len(pkt); i++ {
		pkt[i] = byte(i * 7)
	}

	// 1st attempt: 1360B exceeds wireLimit -> EMSGSIZE, effectiveMaxPayload drops 1360 -> 1296.
	if err := tx.Send(LegVideo1, pkt, true); !errors.Is(err, syscall.EMSGSIZE) {
		t.Fatalf("expected EMSGSIZE on 1st 1360B send, got %v", err)
	}
	if got := tx.MaxPayloadSize(); got != 1360-emsgsizeStepBytes {
		t.Fatalf("expected MaxPayloadSize=%d after 1st EMSGSIZE, got %d", 1360-emsgsizeStepBytes, got)
	}

	// 2nd attempt: 1360B now splits evenly into 2x 684B shards (<= 1260B), arriving bit-exact!
	if err := tx.Send(LegVideo1, pkt, true); err != nil {
		t.Fatalf("expected 2nd send to succeed with balanced fragmentation at %dB, got %v", tx.MaxPayloadSize(), err)
	}
	select {
	case got := <-deliveredCh:
		if !bytes.Equal(got, pkt) {
			t.Fatalf("reassembled payload mismatch after EMSGSIZE downshift: got len=%d want len=%d", len(got), len(pkt))
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for reassembled payload after EMSGSIZE auto-downshift")
	}

	// Repeated EMSGSIZE must clamp at emsgsizeFloorPayload (MinTunnelMaxPayloadSize = 512B).
	for i := 0; i < 20; i++ {
		tx.handleEMSGSIZE(syscall.EMSGSIZE)
	}
	if got := tx.MaxPayloadSize(); got != emsgsizeFloorPayload {
		t.Fatalf("expected floor MaxPayloadSize=%d, got %d", emsgsizeFloorPayload, got)
	}
}

func TestSenderRelayDPLPMTUDBlackholeAutoShrink(t *testing.T) {
	const sessionID = uint32(0x55AA1180)
	deliveredCh := make(chan []byte, 4)

	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID: sessionID,
		Mode:      ModePhase2FECRTX,
		OnDeliver: func(_ LegID, payload []byte, _ bool, _ bool) {
			cp := make([]byte, len(payload))
			copy(cp, payload)
			deliveredCh <- cp
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer rx.Close()

	tx, err := NewSenderRelay(SenderConfig{
		SessionID:      sessionID,
		Mode:           ModePhase2FECRTX,
		ListenAddr:     "127.0.0.1:0",
		RemoteAddr:     rx.LocalAddr(),
		MaxPayloadSize: DefaultTunnelMaxPayloadSize, // 1180B
		PingInterval:   15 * time.Millisecond,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Close()

	// Simulate silent downstream MTU blackhole (no EMSGSIZE): any outer datagram
	// > HeaderSize + 1080B is silently dropped, while smaller datagrams pass!
	const pathWireLimit = HeaderSize + 1080
	tx.setWriteToRemoteHook(func(wire []byte, remote netip.AddrPort) (int, error) {
		if len(wire) > pathWireLimit {
			return len(wire), nil // silent drop like SNAT/5G blackhole
		}
		return tx.conn.WriteToUDPAddrPort(wire, remote)
	})

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if tx.MaxPayloadSize() <= 1080 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if got := tx.MaxPayloadSize(); got != 1080 {
		t.Fatalf("expected DPLPMTUD auto-shrink from 1180B to 1080B under silent blackhole, got %dB", got)
	}

	// Now a 1300B video packet splits into balanced ~654B shards and arrives bit-exact!
	pkt := bytes.Repeat([]byte{0x5A}, 1300)
	if err := tx.Send(LegVideo1, pkt, true); err != nil {
		t.Fatalf("Send after DPLPMTUD shrink failed: %v", err)
	}
	select {
	case got := <-deliveredCh:
		if !bytes.Equal(got, pkt) {
			t.Fatalf("reassembled payload mismatch: got len=%d want len=%d", len(got), len(pkt))
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for video packet after DPLPMTUD shrink")
	}
}

func TestRTXBufferContinuousSlabConcurrentNoRace(t *testing.T) {
	buf := NewRTXBuffer(RTXBufferConfig{
		Capacity:   256,
		MaxAge:     250 * time.Millisecond,
		MaxRetries: 4,
	})
	if len(buf.backing) != 256*MaxPayloadSize {
		t.Fatalf("expected contiguous slab len=%d, got %d", 256*MaxPayloadSize, len(buf.backing))
	}

	base := time.Now()
	// Verify variable lengths (0B, 1B, 777B, MaxPayloadSize) roundtrip bit-for-bit from slab.
	lens := []int{0, 1, 777, MaxPayloadSize}
	for i, sz := range lens {
		seq := uint32(i + 1)
		p := make([]byte, sz)
		for j := range p {
			p[j] = byte((i*53 + j*19) & 0xff)
		}
		buf.Store(Header{Type: TypeData, OuterSeq: seq, LegID: LegVideo1}, p, base)
		h, got, ok := buf.LookupForRTX(seq, base.Add(1*time.Millisecond), 10*time.Millisecond)
		if !ok || h.OuterSeq != seq || h.Type != TypeRTX || !bytes.Equal(got, p) {
			t.Fatalf("slab roundtrip failed for len=%d: ok=%v hdr=%+v gotLen=%d", sz, ok, h, len(got))
		}
	}

	// Concurrent Store + LookupForRTXInto + DropOlderThan + CancelAll under -race.
	var wg sync.WaitGroup
	wg.Add(4)
	go func() {
		defer wg.Done()
		var p [MaxPayloadSize]byte
		for i := uint32(1); i <= 2000; i++ {
			sz := int(i % (MaxPayloadSize + 1))
			if sz > 0 {
				p[0] = byte(i)
				p[sz-1] = byte(i >> 8)
			}
			buf.Store(Header{Type: TypeData, OuterSeq: i, LegID: LegVideo1}, p[:sz], base.Add(time.Duration(i)*100*time.Microsecond))
		}
	}()
	for reader := 0; reader < 2; reader++ {
		wg.Add(1)
		go func(offset uint32) {
			defer wg.Done()
			var scratch [MaxPayloadSize]byte
			for i := uint32(1); i <= 2000; i++ {
				seq := i + offset
				_, out, ok := buf.LookupForRTXInto(scratch[:0], seq, base.Add(time.Duration(i)*100*time.Microsecond+time.Millisecond), 20*time.Millisecond)
				if ok && len(out) > MaxPayloadSize {
					t.Errorf("invalid payload length %d", len(out))
				}
			}
		}(uint32(reader))
	}
	go func() {
		defer wg.Done()
		for i := 0; i < 40; i++ {
			buf.DropOlderThan(base.Add(time.Duration(i)*10*time.Millisecond), 50*time.Millisecond)
			time.Sleep(100 * time.Microsecond)
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 10; i++ {
			time.Sleep(500 * time.Microsecond)
			buf.CancelAll()
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 50; i++ {
			_, _, _, _ = buf.Stats()
			_ = buf.Cancelled()
		}
	}()
	wg.Wait()
}

func TestReceiverPayloadPoolReleaseAndNoLeaks(t *testing.T) {
	var allocated atomic.Int64
	var released atomic.Int64
	var delivered atomic.Int64

	blockDeliver := make(chan struct{})
	deliverBlocked := make(chan struct{}, 1)

	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:         0xC0019001,
		Mode:              ModePhase2FECRTX,
		DeliveryQueueSize: 1,
		AllocPayload: func(n int) []byte {
			allocated.Add(1)
			return make([]byte, n)
		},
		ReleasePayload: func(b []byte) {
			if b != nil {
				released.Add(1)
			}
		},
		OnDeliver: func(leg LegID, payload []byte, recovered bool, isRTCP bool) {
			select {
			case deliverBlocked <- struct{}{}:
			default:
			}
			<-blockDeliver
			delivered.Add(1)
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	leg := rx.legs[LegVideo1]
	now := time.Now()

	// 1. Complete 2-shard fragment reassembly -> both shard buffers MUST be released!
	relBefore := released.Load()
	s0 := rx.allocPayload(FragmentHeaderSize + 10)
	copy(s0, AppendFragmentHeader(nil, 1, 0, 2))
	s1 := rx.allocPayload(FragmentHeaderSize + 10)
	copy(s1, AppendFragmentHeader(nil, 1, 1, 2))
	if _, ok := rx.routeOrReassemble(leg, pendingDelivery{seq: 1, payload: s0, fragmented: true}, now); ok {
		t.Fatal("expected incomplete after shard 0")
	}
	if _, ok := rx.routeOrReassemble(leg, pendingDelivery{seq: 2, payload: s1, fragmented: true}, now); !ok {
		t.Fatal("expected complete after shard 1")
	}
	if got := released.Load() - relBefore; got != 2 {
		t.Fatalf("expected 2 fragment shard buffers released on completion, got %d", got)
	}

	// 2. Fragment capacity eviction (> maxReassemblyMsgs) -> evicted shards MUST be released!
	relBefore = released.Load()
	for msgID := uint16(10); msgID < 10+maxReassemblyMsgs+15; msgID++ {
		sh := rx.allocPayload(FragmentHeaderSize + 4)
		copy(sh, AppendFragmentHeader(nil, msgID, 0, 2))
		_, _ = rx.routeOrReassemble(leg, pendingDelivery{seq: uint32(msgID), payload: sh, fragmented: true}, now)
	}
	if got := released.Load() - relBefore; got != 15 {
		t.Fatalf("expected 15 evicted fragment shard buffers released, got %d", got)
	}

	// 3. emitDelivery full-queue drop -> dropped payload MUST be released!
	// First item occupies deliverLoop (blocked on blockDeliver); second fills queue cap=1;
	// items 3..7 MUST drop and call ReleasePayload!
	relBefore = released.Load()
	p0 := rx.allocPayload(16)
	rx.emitDelivery(LegVideo1, 100, p0, DeliveryMeta{Method: DeliveredOriginal})
	<-deliverBlocked
	p1 := rx.allocPayload(16)
	rx.emitDelivery(LegVideo1, 101, p1, DeliveryMeta{Method: DeliveredOriginal})
	for i := 0; i < 5; i++ {
		pDrop := rx.allocPayload(16)
		rx.emitDelivery(LegVideo1, uint32(102+i), pDrop, DeliveryMeta{Method: DeliveredOriginal})
	}
	if got := released.Load() - relBefore; got != 5 {
		t.Fatalf("expected 5 dropped delivery payloads released, got %d (deliveryDrops=%d)", got, rx.Metrics().DeliveryDrops)
	}

	// Unblock delivery and close rx -> remaining incomplete fragments in fragMap MUST also be released!
	close(blockDeliver)
	if err := rx.Close(); err != nil {
		t.Fatal(err)
	}

	// Every allocated buffer was either delivered to OnDeliver or returned to ReleasePayload.
	if got := delivered.Load() + released.Load(); got != allocated.Load() {
		t.Fatalf("pool accounting leak: allocated=%d, delivered(%d)+released(%d)=%d",
			allocated.Load(), delivered.Load(), released.Load(), got)
	}
}

func TestRecoverySamplesRingBufferP99(t *testing.T) {
	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID: 0x5A091E01,
		Mode:      ModePhase2FECRTX,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer rx.Close()

	// Record 4000 stale high-latency samples (100ms), then overwrite entire 1024-slot ring
	// with 1024 fresh low-latency samples (1ms..1024ms in microseconds: 1000us..2023us).
	for i := 0; i < 4000; i++ {
		rx.recordRecoveryLatency(100 * time.Millisecond)
	}
	for i := 1; i <= recoveryLatencyRingSize; i++ {
		rx.recordRecoveryLatency(time.Duration(i) * 10 * time.Microsecond) // 10us .. 10.24ms
	}

	m := rx.Metrics()
	if len(m.RecoveryLatencySamples) != recoveryLatencyRingSize {
		t.Fatalf("expected ring cap %d samples, got %d", recoveryLatencyRingSize, len(m.RecoveryLatencySamples))
	}
	if m.P99RecoveryLatency >= 20*time.Millisecond {
		t.Fatalf("old 100ms samples should have been evicted from 1024-slot ring; got P99=%v", m.P99RecoveryLatency)
	}
	wantP50 := 513 * 10 * time.Microsecond
	if m.P50RecoveryLatency != wantP50 {
		t.Fatalf("P50=%v, want %v", m.P50RecoveryLatency, wantP50)
	}
	ringN := recoveryLatencyRingSize
	wantP99Idx := int(float64(ringN-1) * 0.99)
	wantP99 := time.Duration(wantP99Idx+1) * 10 * time.Microsecond
	if m.P99RecoveryLatency != wantP99 {
		t.Fatalf("P99=%v, want %v", m.P99RecoveryLatency, wantP99)
	}
}

func TestIdleTickLoopLowWakeupsAndFastFECDecode(t *testing.T) {
	t.Run("idle SenderRelay and ReceiverRelay avoid 1ms polling storm", func(t *testing.T) {
		rx, err := NewReceiverRelay(ReceiverConfig{
			SessionID: 0x1D1E0001,
			Mode:      ModePhase2FECRTX,
		})
		if err != nil {
			t.Fatal(err)
		}
		defer rx.Close()

		tx, err := NewSenderRelay(SenderConfig{
			SessionID:  0x1D1E0001,
			Mode:       ModePhase2FECRTX,
			RemoteAddr: rx.LocalAddr(),
		})
		if err != nil {
			t.Fatal(err)
		}
		defer tx.Close()
		rx.SetSenderAddr(tx.LocalAddr())

		// Let initial startup wakeups settle, then measure wakeups over 160ms of idle time.
		time.Sleep(30 * time.Millisecond)
		txBefore := tx.tickWakeups.Load()
		rxBefore := rx.tickWakeups.Load()
		time.Sleep(160 * time.Millisecond)
		txWakeups := tx.tickWakeups.Load() - txBefore
		rxWakeups := rx.tickWakeups.Load() - rxBefore

		// With 1ms ticker this would be ~160 wakeups each; dynamic timer runs at ~20ms/40ms!
		if txWakeups > 25 {
			t.Fatalf("idle SenderRelay woke up %d times in 160ms (expected <= 25, not 1ms polling)", txWakeups)
		}
		if rxWakeups > 20 {
			t.Fatalf("idle ReceiverRelay woke up %d times in 160ms (expected <= 20, not 1ms polling)", rxWakeups)
		}
	})

	t.Run("attemptFECDecodeLocked decodes immediately without 3ms stall when k shards and reorder confirmed", func(t *testing.T) {
		rx, err := NewReceiverRelay(ReceiverConfig{
			SessionID: 0xFEC0FA57,
			Mode:      ModePhase2FECRTX,
		})
		if err != nil {
			t.Fatal(err)
		}
		defer rx.Close()

		codec := NewRSCodec()
		pkts := [][]byte{
			[]byte("shard-0-payload"),
			[]byte("shard-1-payload"),
			[]byte("shard-2-payload"),
			[]byte("shard-3-payload"),
		}
		parity, maxLen, err := codec.EncodeGroup(pkts, 1)
		if err != nil {
			t.Fatal(err)
		}

		leg := rx.legs[LegVideo1]
		now := time.Now()
		// Deliver shards 0, 1, 3 (drop shard 2), plus post-group seq 5 so reorder is confirmed!
		for _, idx := range []int{0, 1, 3} {
			rx.handleDataPacket(leg, Header{
				Type:       TypeData,
				SessionID:  0xFEC0FA57,
				LegID:      LegVideo1,
				OuterSeq:   uint32(1 + idx),
				FECGroupID: 1,
				FECIdx:     uint8(idx),
				FECK:       4,
				FECM:       1,
			}, pkts[idx], now, false)
		}
		// Arrival of seq 5 (next group) confirms reorder window for group [1..4].
		rx.handleDataPacket(leg, Header{
			Type:       TypeData,
			SessionID:  0xFEC0FA57,
			LegID:      LegVideo1,
			OuterSeq:   5,
			FECGroupID: 2,
			FECIdx:     0,
			FECK:       4,
			FECM:       1,
		}, []byte("next-group-pkt"), now, false)

		// Now parity 0 arrives at the EXACT same timestamp (0ms elapsed): MUST decode immediately!
		rx.handleParityPacket(leg, Header{
			Type:       TypeFECParity,
			SessionID:  0xFEC0FA57,
			LegID:      LegVideo1,
			OuterSeq:   1,
			FECGroupID: 1,
			FECIdx:     0,
			FECK:       4,
			FECM:       1,
			OrigLen:    uint16(maxLen),
		}, parity[0], now)

		if got := rx.fecRecovered.Load(); got != 1 {
			t.Fatalf("expected immediate 0ms FEC recovery once k shards + post-group seq arrived, got FECRecovered=%d", got)
		}
	})
}

func TestOWRD30sDriftRefreshAndLowRTTLANFECCap(t *testing.T) {
	t.Run("owrdTracker 30s sliding window refreshes baseline under long-session crystal drift", func(t *testing.T) {
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		now := time.Unix(5000, 0)
		ctrl.OnRTT(10 * time.Millisecond)

		// Simulate +1ms per 10 seconds crystal clock drift over 180 seconds (+18ms cumulative drift).
		// Without a 30s sliding window refresh, this exceeds ElevatedQueueThreshold (16ms)!
		for sec := 0; sec <= 180; sec++ {
			drift := time.Duration(sec*100) * time.Microsecond // +0.1ms/s -> +18ms at 180s
			sendNS := now.UnixNano()
			recvNS := sendNS + int64(5*time.Millisecond+drift)
			ctrl.OnPhysicalTimingProbe(sendNS, recvNS, now)
			now = now.Add(1 * time.Second)
		}

		snap := ctrl.Snapshot()
		if snap.Logical.CongestionSignal != CongestionNone {
			t.Fatalf("clock drift over 180s must NOT cause false congestion, got %v (cleanOWRD=%v)",
				snap.Logical.CongestionSignal, snap.Logical.CleanOWRD)
		}
		if snap.Logical.CleanOWRD >= 5*time.Millisecond {
			t.Fatalf("expected CleanOWRD < 5ms with 30s sliding window baseline refresh, got %v", snap.Logical.CleanOWRD)
		}
	})

	t.Run("low RTT (<12ms) light random loss (<2.5%, maxBurst<=1) caps FEC m <= 1", func(t *testing.T) {
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		now := time.Now()

		// First ramp up to m=3 under high loss (10%) on LAN RTT=6ms.
		ctrl.OnRTT(6 * time.Millisecond)
		ctrl.ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 100, // 10%
			MaxBurstLen:     1,
			CongestionState: uint8(CongestionNone),
			RTTUS:           6000,
		}, now)
		if m := ctrl.CurrentM(); m < 3 {
			t.Fatalf("expected m>=3 at 10%% loss even on low-RTT LAN, got %d", m)
		}

		// Now loss drops to 1.8% (< 2.5%) with maxBurst=1 on RTT=6ms (< 12ms):
		// RTT-aware LAN policy MUST immediately cap m <= 1!
		now = now.Add(40 * time.Millisecond)
		ctrl.ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 18, // 1.8%
			MaxBurstLen:     1,
			CongestionState: uint8(CongestionNone),
			RTTUS:           6000,
		}, now)
		if m := ctrl.CurrentM(); m > 1 {
			t.Fatalf("expected m <= 1 for RTT=6ms (<12ms), rawLoss=1.8%% (<2.5%%), maxBurst=1, got %d", m)
		}

		// If burst loss occurs (maxBurst=4, burstAvg=3.0) on low-RTT LAN, FEC MUST still ramp > 1!
		now = now.Add(40 * time.Millisecond)
		ctrl.ApplyRemoteTelemetry(TelemetryReport{
			RawLossPermille: 20, // 2.0%
			MaxBurstLen:     4,
			BurstAvgTenths:  30,
			CongestionState: uint8(CongestionNone),
			RTTUS:           6000,
		}, now)
		if m := ctrl.CurrentM(); m < 3 {
			t.Fatalf("expected bursty loss (maxBurst=4) to still ramp FEC m>=3, got %d", m)
		}
	})

	t.Run("DualLayerRCTL atomic lock-free reads concurrent with writers", func(t *testing.T) {
		ctrl := NewDualLayerRCTL(RCTLConfig{NominalK: 8, MaxM: 4})
		var wg sync.WaitGroup
		wg.Add(3)
		go func() {
			defer wg.Done()
			now := time.Now()
			for i := 1; i <= 500; i++ {
				now = now.Add(time.Millisecond)
				ctrl.OnRTT(time.Duration(5+i%20) * time.Millisecond)
				ctrl.OnOriginalPacket(uint32(i), now)
				if i%10 == 0 {
					ctrl.OnPhysicalTimingProbe(now.UnixNano(), now.Add(6*time.Millisecond).UnixNano(), now)
				}
			}
		}()
		for r := 0; r < 2; r++ {
			go func() {
				defer wg.Done()
				for i := 0; i < 2000; i++ {
					_ = ctrl.CurrentM()
					_ = ctrl.CongestionSignal()
					_ = ctrl.RTT()
					_ = ctrl.LastRTT()
					_ = ctrl.HasPhysicalLoss()
					_ = ctrl.PhysicalOWRD()
				}
			}()
		}
		wg.Wait()
	})
}
