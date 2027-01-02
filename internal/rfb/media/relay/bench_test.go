package relay

import (
	"net"
	"sync"
	"testing"
	"time"
)

func BenchmarkAppendParsePacket(b *testing.B) {
	payload := make([]byte, 1300)
	for i := range payload {
		payload[i] = byte(i)
	}
	hdr := Header{
		Magic:      ProtocolMagic,
		Version:    ProtocolVersion,
		Type:       TypeData,
		SessionID:  0x12345678,
		LegID:      LegVideo1,
		Flags:      FlagFECEnabled,
		OuterSeq:   1,
		FECGroupID: 1,
		FECIdx:     0,
		FECK:       8,
		FECM:       2,
	}
	var wireBuf [HeaderSize + MaxPayloadSize]byte
	b.SetBytes(int64(HeaderSize + len(payload)))
	b.ReportAllocs()
	for b.Loop() {
		hdr.OuterSeq++
		wire, err := AppendPacket(wireBuf[:0], hdr, payload)
		if err != nil {
			b.Fatal(err)
		}
		if _, _, err := ParsePacket(wire); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkRSFECEncode8x2(b *testing.B) {
	codec := NewRSCodec()
	pkts := make([][]byte, 8)
	for i := range pkts {
		pkts[i] = make([]byte, 1300)
		for j := range pkts[i] {
			pkts[i][j] = byte(i*37 + j)
		}
	}
	b.SetBytes(8 * 1300)
	b.ReportAllocs()
	for b.Loop() {
		if _, _, err := codec.EncodeGroup(pkts, 2); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkRSFECEncodeInto8x2(b *testing.B) {
	codec := NewRSCodec()
	pkts := make([][]byte, 8)
	for i := range pkts {
		pkts[i] = make([]byte, 1300)
		for j := range pkts[i] {
			pkts[i][j] = byte(i*37 + j)
		}
	}
	var backing [MaxParityShards * (2 + MaxPayloadSize)]byte
	var paritySlices [MaxParityShards][]byte
	b.SetBytes(8 * 1300)
	b.ReportAllocs()
	for b.Loop() {
		if _, _, err := codec.EncodeGroupInto(backing[:], paritySlices[:0], pkts, 2); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkRSFECDecode8x2(b *testing.B) {
	codec := NewRSCodec()
	pkts := make([][]byte, 8)
	for i := range pkts {
		pkts[i] = make([]byte, 1300)
		for j := range pkts[i] {
			pkts[i][j] = byte(i*37 + j)
		}
	}
	parity, maxLen, err := codec.EncodeGroup(pkts, 2)
	if err != nil {
		b.Fatal(err)
	}

	b.Run("1Loss", func(b *testing.B) {
		data := make([][]byte, 8)
		copy(data, pkts)
		data[3] = nil
		b.SetBytes(8 * 1300)
		b.ReportAllocs()
		for b.Loop() {
			if _, _, err := codec.DecodeGroup(8, 2, data, parity, maxLen); err != nil {
				b.Fatal(err)
			}
		}
	})

	b.Run("2Loss", func(b *testing.B) {
		data := make([][]byte, 8)
		copy(data, pkts)
		data[2] = nil
		data[6] = nil
		b.SetBytes(8 * 1300)
		b.ReportAllocs()
		for b.Loop() {
			if _, _, err := codec.DecodeGroup(8, 2, data, parity, maxLen); err != nil {
				b.Fatal(err)
			}
		}
	})
}

func BenchmarkSenderRelaySendPacket(b *testing.B) {
	sink, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		b.Fatal(err)
	}
	defer sink.Close()
	_ = sink.SetReadBuffer(4 << 20)

	// Drain sink so loopback UDP writes never stall.
	done := make(chan struct{})
	go func() {
		buf := make([]byte, 2048)
		for {
			if _, err := sink.Read(buf); err != nil {
				close(done)
				return
			}
		}
	}()
	defer func() {
		_ = sink.Close()
		<-done
	}()

	payload := make([]byte, 1280)
	for i := range payload {
		payload[i] = byte(i)
	}

	for _, tc := range []struct {
		name      string
		rawLossPM uint16
	}{
		{"CleanLAN_m0", 0},
		{"FEC_8x2", 40}, // 4% loss -> m=2
	} {
		b.Run(tc.name, func(b *testing.B) {
			tx, err := NewSenderRelay(SenderConfig{
				SessionID:  0xABCDEF01,
				Mode:       ModePhase2FECRTX,
				ListenAddr: "127.0.0.1:0",
				RemoteAddr: sink.LocalAddr().(*net.UDPAddr),
				NominalK:   8,
				MaxM:       4,
			})
			if err != nil {
				b.Fatal(err)
			}
			defer tx.Close()

			if tc.rawLossPM > 0 {
				tx.RCTL().ApplyRemoteTelemetry(TelemetryReport{
					RawLossPermille: tc.rawLossPM,
					CongestionState: uint8(CongestionNone),
				}, time.Now())
			}

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			b.ResetTimer()
			for b.Loop() {
				if err := tx.SendPacket(LegVideo1, payload, false, false); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

func BenchmarkReceiverHandleDataPacket(b *testing.B) {
	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:  0xABCDEF01,
		Mode:       ModePhase2FECRTX,
		ListenAddr: "127.0.0.1:0",
		OnDeliver:  func(LegID, []byte, bool, bool) {},
	})
	if err != nil {
		b.Fatal(err)
	}
	defer rx.Close()

	payload := make([]byte, 1280)
	for i := range payload {
		payload[i] = byte(i)
	}
	leg := rx.legs[LegVideo1]
	now := time.Now()

	b.Run("CleanLAN_m0", func(b *testing.B) {
		hdr := Header{
			Magic:     ProtocolMagic,
			Version:   ProtocolVersion,
			Type:      TypeData,
			SessionID: 0xABCDEF01,
			LegID:     LegVideo1,
		}
		var seq uint32 = 1
		b.SetBytes(int64(len(payload)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			hdr.OuterSeq = seq
			seq++
			rx.handleDataPacket(leg, hdr, payload, now, false)
		}
	})

	b.Run("FEC_m2_InOrder", func(b *testing.B) {
		hdr := Header{
			Magic:     ProtocolMagic,
			Version:   ProtocolVersion,
			Type:      TypeData,
			SessionID: 0xABCDEF01,
			LegID:     LegVideo1,
			Flags:     FlagFECEnabled,
			FECK:      8,
			FECM:      2,
		}
		var seq uint32 = 1_000_000
		var gid uint16 = 1
		var idx uint8
		b.SetBytes(int64(len(payload)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			hdr.OuterSeq = seq
			hdr.FECGroupID = gid
			hdr.FECIdx = idx
			seq++
			idx++
			if idx == 8 {
				idx = 0
				gid++
			}
			rx.handleDataPacket(leg, hdr, payload, now, false)
		}
	})

	b.Run("DuplicateDrop", func(b *testing.B) {
		hdr := Header{
			Magic:     ProtocolMagic,
			Version:   ProtocolVersion,
			Type:      TypeData,
			SessionID: 0xABCDEF01,
			LegID:     LegAudio,
			Flags:     FlagDuplicate,
			OuterSeq:  42,
		}
		audioLeg := rx.legs[LegAudio]
		audioLeg.dedup.TryAccept(42)
		b.SetBytes(int64(len(payload)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			rx.handleDataPacket(audioLeg, hdr, payload, now, false)
		}
	})

	b.Run("Pooled_FEC_m2_InOrder", func(b *testing.B) {
		var pool = sync.Pool{New: func() any { return new([MaxPayloadSize]byte) }}
		prx, err := NewReceiverRelay(ReceiverConfig{
			SessionID:  0xABCDEF01,
			Mode:       ModePhase2FECRTX,
			ListenAddr: "127.0.0.1:0",
			AllocPayload: func(n int) []byte {
				bp := pool.Get().(*[MaxPayloadSize]byte)
				return bp[:n]
			},
			OnDeliver: func(_ LegID, p []byte, _ bool, _ bool) {
				if cap(p) == MaxPayloadSize {
					pool.Put((*[MaxPayloadSize]byte)(p[:MaxPayloadSize]))
				}
			},
		})
		if err != nil {
			b.Fatal(err)
		}
		defer prx.Close()
		pleg := prx.legs[LegVideo1]
		hdr := Header{
			Magic:     ProtocolMagic,
			Version:   ProtocolVersion,
			Type:      TypeData,
			SessionID: 0xABCDEF01,
			LegID:     LegVideo1,
			Flags:     FlagFECEnabled,
			FECK:      8,
			FECM:      2,
		}
		var seq uint32 = 1
		var gid uint16 = 1
		var idx uint8
		b.SetBytes(int64(len(payload)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			hdr.OuterSeq = seq
			hdr.FECGroupID = gid
			hdr.FECIdx = idx
			seq++
			idx++
			if idx == 8 {
				idx = 0
				gid++
			}
			prx.handleDataPacket(pleg, hdr, payload, now, false)
		}
	})
}

func BenchmarkGapDetectorAndRTX(b *testing.B) {
	now := time.Now()
	b.Run("RTXBuffer_StoreAndLookup", func(b *testing.B) {
		rtx := NewRTXBuffer(RTXBufferConfig{})
		payload := make([]byte, 1280)
		hdr := Header{Type: TypeData, LegID: LegVideo1}
		var seq uint32 = 1
		// Warm up ring slots.
		for i := uint32(1); i <= DefaultRTXCapacity; i++ {
			hdr.OuterSeq = i
			rtx.Store(hdr, payload, now)
		}
		seq = DefaultRTXCapacity + 1
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			hdr.OuterSeq = seq
			rtx.Store(hdr, payload, now)
			if _, _, ok := rtx.LookupForRTX(seq, now, 20*time.Millisecond); !ok {
				b.Fatal("expected RTX hit")
			}
			seq++
		}
	})

	b.Run("RTXBuffer_StoreAndLookupInto", func(b *testing.B) {
		rtx := NewRTXBuffer(RTXBufferConfig{})
		payload := make([]byte, 1280)
		hdr := Header{Type: TypeData, LegID: LegVideo1}
		var scratch [MaxPayloadSize]byte
		for i := uint32(1); i <= DefaultRTXCapacity; i++ {
			hdr.OuterSeq = i
			rtx.Store(hdr, payload, now)
		}
		var seq uint32 = DefaultRTXCapacity + 1
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			hdr.OuterSeq = seq
			rtx.Store(hdr, payload, now)
			if _, _, ok := rtx.LookupForRTXInto(scratch[:0], seq, now, 20*time.Millisecond); !ok {
				b.Fatal("expected RTX hit")
			}
			seq++
		}
	})

	b.Run("GapDetector_InOrderAndPoll", func(b *testing.B) {
		g := NewGapDetector(GapDetectorConfig{})
		var seq uint32 = 1
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			g.OnOriginalSeq(seq, now, false, nil)
			_, _ = g.PollNACKs(now, 20*time.Millisecond)
			seq++
		}
	})

	b.Run("GapDetector_WithPendingGapPoll", func(b *testing.B) {
		g := NewGapDetector(GapDetectorConfig{})
		g.OnOriginalSeq(1, now, false, nil)
		g.OnOriginalSeq(5, now, false, nil) // 3 missing gaps waiting in grace
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			_, _ = g.PollNACKs(now.Add(time.Millisecond), 20*time.Millisecond)
		}
	})
}

func BenchmarkReceiverMetricsVsCounters(b *testing.B) {
	rx, err := NewReceiverRelay(ReceiverConfig{
		SessionID:  0xABCDEF01,
		Mode:       ModePhase2FECRTX,
		ListenAddr: "127.0.0.1:0",
	})
	if err != nil {
		b.Fatal(err)
	}
	defer rx.Close()
	for i := 0; i < 10000; i++ {
		rx.recordRecoveryLatency(time.Duration(10000-i) * time.Microsecond)
	}
	b.Run("Metrics_10kSamples", func(b *testing.B) {
		b.ReportAllocs()
		for b.Loop() {
			_ = rx.Metrics()
		}
	})
	b.Run("RecoveryCounters_LockFree", func(b *testing.B) {
		b.ReportAllocs()
		for b.Loop() {
			_, _, _ = rx.RecoveryCounters()
		}
	})
}
