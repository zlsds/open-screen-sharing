package media

import (
	"bytes"
	"encoding/binary"
	"errors"
	"math"
	"net"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

func TestStreamRestartWithoutAnswerReachesErrStreamSilent(t *testing.T) {
	runCase := func(t *testing.T, sendSamePorts bool) {
		sink := streamTestSink{stopped: make(chan error, 1)}
		restarts := 0
		var stream *Stream
		ports := &Ports{
			Video: Leg{Port: 5004, Enabled: true},
			Audio: Leg{Port: 5006, Enabled: true},
		}
		stream = NewStream(StreamConfig{
			Offer: &Offer{},
			Sink:  sink,
			Restart: func() bool {
				restarts++
				// Production callers (virtualdisplay.go) call ExpectRestart() when
				// reconfiguring the virtual display in response to silence.
				stream.ExpectRestart()
				return true
			},
		})
		stream.ports = ports
		now := time.Unix(100, 0)
		video := &leg{heardSenderReport: true, lastHeardAt: now.Add(-time.Minute)}
		video.heard.Store(true)
		stream.video = video

		// Initial heartbeat timeout triggers restart #1 and sets restartedAt without setting answeredAt.
		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stopped on first restart attempt")
		}
		if restarts != 1 || stream.restartedAt.IsZero() {
			t.Fatalf("after first restart: restarts=%d restartedAt=%v", restarts, stream.restartedAt)
		}
		if sendSamePorts {
			if err := stream.handlePorts(ports); err != nil {
				t.Fatalf("handlePorts(same ports) failed: %v", err)
			}
			if stream.restartedAt.IsZero() {
				t.Fatal("same-port handlePorts cleared restartedAt before Answer arrived")
			}
		}

		// Within restartReconfigureLimit (including past 3s restartLimit), must NOT trigger another restart.
		if stream.checkVideoSilence(video, nil, now.Add(restartLimit+time.Millisecond)) {
			t.Fatal("stopped prematurely at restartLimit before restartReconfigureLimit")
		}
		if restarts != 1 {
			t.Fatalf("unexpected restart at restartLimit before restartReconfigureLimit: restarts=%d", restarts)
		}
		if stream.checkVideoSilence(video, nil, now.Add(restartReconfigureLimit)) {
			t.Fatal("stopped within restartReconfigureLimit")
		}
		if restarts != 1 {
			t.Fatalf("unexpected restart within restartReconfigureLimit: restarts=%d", restarts)
		}

		// Peer NEVER sends a new Answer: subsequent restartReconfigureLimit expirations must
		// still advance retries (even after ExpectRestart and same-port Ports) and
		// terminate with ErrStreamSilent instead of deadlocking.
		now = now.Add(restartReconfigureLimit + time.Millisecond)
		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stopped before exhausting restart budget")
		}
		if restarts != 2 {
			t.Fatalf("restarts after second timeout = %d, want 2", restarts)
		}
		if sendSamePorts {
			if err := stream.handlePorts(ports); err != nil {
				t.Fatalf("second handlePorts(same ports) failed: %v", err)
			}
		}

		now = now.Add(restartReconfigureLimit + time.Millisecond)
		if !stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stream did not stop after exhausting restart budget without Answer")
		}
		if restarts != restartAttempts {
			t.Fatalf("restarts = %d, want %d", restarts, restartAttempts)
		}
		select {
		case err := <-sink.stopped:
			if !errors.Is(err, ErrStreamSilent) {
				t.Fatalf("StreamStopped error = %v, want %v", err, ErrStreamSilent)
			}
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for StreamStopped")
		}
	}

	t.Run("ExpectRestart without Ports or Answer", func(t *testing.T) {
		runCase(t, false)
	})
	t.Run("ExpectRestart with same-port Ports and no Answer", func(t *testing.T) {
		runCase(t, true)
	})
	t.Run("ExpectRestart with late RTCP packet and no Answer", func(t *testing.T) {
		sink := streamTestSink{stopped: make(chan error, 1)}
		restarts := 0
		var stream *Stream
		stream = NewStream(StreamConfig{
			Offer: &Offer{},
			Sink:  sink,
			Restart: func() bool {
				restarts++
				stream.ExpectRestart()
				return true
			},
		})
		now := time.Unix(200, 0)
		video := &leg{heardSenderReport: true, lastHeardAt: now.Add(-time.Minute)}
		video.heard.Store(true)
		stream.video = video

		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stopped on first restart attempt")
		}
		if restarts != 1 || stream.restartedAt.IsZero() {
			t.Fatalf("after first restart: restarts=%d restartedAt=%v", restarts, stream.restartedAt)
		}
		// Simulate a late RTCP report arriving from the old video stream while waiting for a new Answer:
		// it marks video.heard=true and updates lastHeardAt, but must NOT clear restartedAt or block timeout.
		stream.access.Lock()
		video.lastHeardAt = now.Add(time.Second)
		video.heard.Store(true)
		stream.access.Unlock()

		now = now.Add(restartReconfigureLimit + time.Millisecond)
		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stopped before exhausting restart budget")
		}
		if restarts != 2 {
			t.Fatalf("restarts after late RTCP = %d, want 2", restarts)
		}

		// Repeat late RTCP before final timeout.
		stream.access.Lock()
		video.lastHeardAt = now.Add(time.Second)
		video.heard.Store(true)
		stream.access.Unlock()

		now = now.Add(restartReconfigureLimit + time.Millisecond)
		if !stream.checkVideoSilence(video, nil, now) {
			t.Fatal("stream did not stop after exhausting restart budget with late RTCP")
		}
		if restarts != restartAttempts {
			t.Fatalf("restarts = %d, want %d", restarts, restartAttempts)
		}
		select {
		case err := <-sink.stopped:
			if !errors.Is(err, ErrStreamSilent) {
				t.Fatalf("StreamStopped error = %v, want %v", err, ErrStreamSilent)
			}
		case <-time.After(time.Second):
			t.Fatal("StreamStopped was not called")
		}
	})
}

type transientErrorReader struct {
	err      error
	released atomic.Int64
}

func (r *transientErrorReader) Read() ([][]byte, error)  { return nil, r.err }
func (r *transientErrorReader) Release()                 { r.released.Add(1) }
func (r *transientErrorReader) DroppedOversized() uint64 { return 0 }

func TestReceiveVideoSustainedTransientUDPErrorStops(t *testing.T) {
	sink := streamTestSink{stopped: make(chan error, 1)}
	reader := &transientErrorReader{err: syscall.ENETDOWN}
	s := NewStream(StreamConfig{Offer: &Offer{}, Sink: sink})
	s.transientDeadline = 40 * time.Millisecond
	s.video = &leg{
		reader:  reader,
		sources: make(map[uint32]*receptionStats),
	}
	s.wg.Add(1)
	go s.receiveVideo(s.video)

	select {
	case err := <-sink.stopped:
		if !errors.Is(err, syscall.ENETDOWN) {
			t.Fatalf("StreamStopped error = %v, want ENETDOWN", err)
		}
	case <-time.After(time.Second):
		_ = s.Close()
		t.Fatal("receiveVideo spun forever on sustained ENETDOWN")
	}
	s.wg.Wait()
	if reader.released.Load() == 0 {
		t.Fatal("receiveVideo did not call reader.Release() on exit")
	}
}

func TestStreamCloseNilSinkDoesNotPanic(t *testing.T) {
	s := NewStream(StreamConfig{})
	if err := s.Close(); err != nil {
		t.Fatalf("Close() = %v, want nil", err)
	}
	// Give the internal StreamStopped goroutine a moment to finish cleanly.
	time.Sleep(10 * time.Millisecond)
}

func TestDecodeBinaryPlistTableOffsetOverflow(t *testing.T) {
	cases := []struct {
		name        string
		offsetSize  byte
		objectCount uint64
		tableOffset uint64
	}{
		{"max uint64 wraps to 0", 1, 1, math.MaxUint64},
		{"wrap past body length", 8, 2, math.MaxUint64 - 7},
		{"tableOffset past body", 1, 1, 100},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			data := make([]byte, 8+32)
			copy(data, "bplist00")
			trailer := data[len(data)-32:]
			trailer[6] = tc.offsetSize
			trailer[7] = 1
			binary.BigEndian.PutUint64(trailer[8:16], tc.objectCount)
			binary.BigEndian.PutUint64(trailer[16:24], 0)
			binary.BigEndian.PutUint64(trailer[24:32], tc.tableOffset)

			if _, err := decodeBinaryPlist(data); err == nil {
				t.Fatalf("decodeBinaryPlist accepted overflowing trailer (%+v)", tc)
			}
		})
	}
}

func TestDepacketizerEnforcesTotalAccessUnitSize(t *testing.T) {
	t.Run("appendNAL rejects cumulative AU exceeding maxAccessUnitSize", func(t *testing.T) {
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(accessUnit, bool) {})
		chunk := make([]byte, 1<<20) // 1 MiB NAL
		chunk[0], chunk[1] = 1<<1, 1
		// 31 MiB fits; 32nd MiB (with 4-byte length prefixes) exceeds 32 MiB.
		for i := range 31 {
			if !d.appendNAL(nil, chunk) {
				t.Fatalf("appendNAL failed prematurely at chunk %d", i)
			}
		}
		if d.appendNAL(nil, chunk) {
			t.Fatal("appendNAL allowed total AU to exceed maxAccessUnitSize")
		}
	})

	t.Run("startFragment and continueFragment enforce total AU limit", func(t *testing.T) {
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(accessUnit, bool) {})
		// Pre-fill nalUnits close to maxAccessUnitSize.
		d.nalUnits = make([]byte, maxAccessUnitSize-5)
		if d.startFragment(1<<1, 1) {
			t.Fatal("startFragment succeeded when 4+len(header) exceeds maxAccessUnitSize")
		}
		d.nalUnits = make([]byte, maxAccessUnitSize-10)
		if !d.startFragment(1<<1, 1) {
			t.Fatal("startFragment failed within maxAccessUnitSize")
		}
		if d.continueFragment(make([]byte, 5), true) {
			t.Fatal("continueFragment allowed total AU size to exceed maxAccessUnitSize")
		}
		if d.inFragment {
			t.Fatal("inFragment not cleared after overflow drop")
		}
	})
}

type testBitWriter struct {
	data []byte
	bits int
}

func (w *testBitWriter) writeBit(v uint) {
	byteIdx := w.bits / 8
	if byteIdx >= len(w.data) {
		w.data = append(w.data, 0)
	}
	if v&1 != 0 {
		w.data[byteIdx] |= 1 << (7 - uint(w.bits%8))
	}
	w.bits++
}

func (w *testBitWriter) writeBits(v uint, count int) {
	for i := count - 1; i >= 0; i-- {
		w.writeBit((v >> uint(i)) & 1)
	}
}

func (w *testBitWriter) writeUE(v uint) {
	code := v + 1
	length := 0
	for x := code; x > 1; x >>= 1 {
		length++
	}
	for range length {
		w.writeBit(0)
	}
	w.writeBits(code, length+1)
}

func buildMinimalHEVCSPS(maxSubLayersMinus1 uint, subProfilePresent bool, log2MaxPOCMinus4 uint, longTermPresent bool, longTermPics uint) []byte {
	var w testBitWriter
	w.writeBits(0, 4)                  // sps_video_parameter_set_id
	w.writeBits(maxSubLayersMinus1, 3) // sps_max_sub_layers_minus1
	w.writeBits(1, 1)                  // sps_temporal_id_nesting_flag
	// profile_tier_level: 8 + 32 + 48 + 8 = 96 bits
	w.writeBits(0, 8)
	w.writeBits(0, 32)
	w.writeBits(0, 32)
	w.writeBits(0, 16)
	w.writeBits(0, 8)
	for range maxSubLayersMinus1 {
		if subProfilePresent {
			w.writeBit(1)
		} else {
			w.writeBit(0)
		}
		w.writeBit(0) // level_present
	}
	if maxSubLayersMinus1 > 0 {
		for i := maxSubLayersMinus1; i < 8; i++ {
			w.writeBits(0, 2)
		}
	}
	for range maxSubLayersMinus1 {
		if subProfilePresent {
			w.writeBits(0, 32)
			w.writeBits(0, 32)
			w.writeBits(0, 24)
		}
	}
	w.writeUE(0) // sps_seq_parameter_set_id
	w.writeUE(1) // chroma_format_idc
	w.writeUE(1920)
	w.writeUE(1080)
	w.writeBit(0)               // conformance_window_flag
	w.writeUE(0)                // bit_depth_luma_minus8
	w.writeUE(0)                // bit_depth_chroma_minus8
	w.writeUE(log2MaxPOCMinus4) // log2_max_pic_order_cnt_lsb_minus4
	w.writeBit(0)               // sps_sub_layer_ordering_info_present_flag
	w.writeUE(1)
	w.writeUE(0)
	w.writeUE(0)
	for range 6 {
		w.writeUE(0)
	}
	w.writeBit(0) // scaling_list_enabled_flag
	w.writeBits(0, 2)
	w.writeBit(0) // pcm_enabled_flag
	w.writeUE(0)  // num_short_term_ref_pic_sets
	if longTermPresent {
		w.writeBit(1)
		w.writeUE(longTermPics)
		for range min(longTermPics, 4) {
			w.writeBits(0, int(4+log2MaxPOCMinus4))
			w.writeBit(0)
		}
	} else {
		w.writeBit(0)
	}
	w.writeBits(0, 2)
	w.writeBit(0) // vui_parameters_present_flag
	return w.data
}

func TestParseHEVCColorBoundsAndBitReaderGuards(t *testing.T) {
	t.Run("bitReader.bits guards count<=0, count>64, and overrun", func(t *testing.T) {
		for _, count := range []int{-5, 0, 65, 1000} {
			r := &bitReader{data: []byte{0xff, 0xff}}
			if got := r.bits(count); got != 0 || !r.overrun {
				t.Fatalf("bits(%d) = (%d, overrun=%v), want (0, true)", count, got, r.overrun)
			}
		}
		r := &bitReader{data: []byte{0xff}, overrun: true}
		if got := r.bits(4); got != 0 || r.position != 0 {
			t.Fatalf("overrun reader advanced: got=%d pos=%d", got, r.position)
		}
	})

	t.Run("rejects log2MaxPictureOrderCount > 16", func(t *testing.T) {
		rbsp := buildMinimalHEVCSPS(0, false, 13, false, 0) // 4 + 13 = 17 > 16
		if _, err := parseHEVCColor(&bitReader{data: rbsp}); err == nil {
			t.Fatal("parseHEVCColor accepted log2MaxPictureOrderCount=17")
		}
	})

	t.Run("rejects longTermPictures > 32 without CPU spin", func(t *testing.T) {
		rbsp := buildMinimalHEVCSPS(0, false, 4, true, 1_000_000)
		start := time.Now()
		if _, err := parseHEVCColor(&bitReader{data: rbsp}); err == nil {
			t.Fatal("parseHEVCColor accepted longTermPictures=1_000_000")
		}
		if time.Since(start) > 50*time.Millisecond {
			t.Fatalf("parseHEVCColor took too long on huge longTermPictures: %v", time.Since(start))
		}
	})

	t.Run("accepts valid SPS with sub-layer profile present (88-bit split)", func(t *testing.T) {
		rbsp := buildMinimalHEVCSPS(1, true, 4, false, 0)
		color, err := parseHEVCColor(&bitReader{data: rbsp})
		if err != nil {
			t.Fatalf("parseHEVCColor failed on valid sub-layer SPS: %v", err)
		}
		if color.BitDepth != 8 || color.ChromaFormat != 1 {
			t.Fatalf("unexpected color: %+v", color)
		}
	})
}

func TestDepacketizerRingWraparoundGrowthAndEarlyAbort(t *testing.T) {
	makePkt := func(seq uint16, ts uint32) rtpPacket {
		return rtpPacket{
			marker:      true,
			payloadType: payloadTypeHEVC,
			sequence:    seq,
			timestamp:   ts,
			ssrc:        1,
			payload:     []byte{19 << 1, 1, byte(seq), 0x02},
		}
	}

	t.Run("wraparound across uint16 boundary and growth past 256", func(t *testing.T) {
		var emitted []uint32
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			if damaged {
				t.Fatalf("unexpected damaged unit ts=%d", unit.timestamp)
			}
			emitted = append(emitted, unit.timestamp)
		})

		// Start at 65530.
		d.push(makePkt(65530, 100), 1)
		// Hold packets at 65532..65535 and 0..300 (crossing uint16 wraparound AND > 256 growth!).
		for i := uint16(2); i <= 300; i++ {
			seq := uint16(65530) + i
			d.push(makePkt(seq, 100+uint32(i)*400), int64(i))
		}
		// Duplicate must be ignored cleanly.
		d.push(makePkt(2, 999999), 999)
		if len(d.held) != 512 {
			t.Fatalf("ring capacity = %d, want 512 after growing past 256", len(d.held))
		}
		if d.heldCount != 299 {
			t.Fatalf("heldCount = %d, want 299", d.heldCount)
		}
		ts, since, newer, ok := d.stalled()
		if !ok || ts != 100+2*400 || since != 2 || !newer {
			t.Fatalf("stalled() = (ts=%d, since=%d, newer=%v, ok=%v), want (900, 2, true, true)", ts, since, newer, ok)
		}

		// Deliver missing 65531 -> drains all 299 held packets in exact order!
		d.push(makePkt(65531, 500), 301)
		if d.heldCount != 0 {
			t.Fatalf("heldCount after drain = %d, want 0", d.heldCount)
		}
		if len(emitted) != 301 {
			t.Fatalf("emitted = %d, want 301", len(emitted))
		}
		for i, gotTS := range emitted {
			if want := uint32(100 + i*400); gotTS != want {
				t.Fatalf("emitted[%d] ts = %d, want %d", i, gotTS, want)
			}
		}

		// Reset shrinks ring back when > initialHeldCap.
		d.reset()
		if d.held != nil {
			t.Fatalf("reset did not shrink oversized ring (len=%d)", len(d.held))
		}
	})

	t.Run("drainHeld aborts early when pendingReset is set", func(t *testing.T) {
		pendingReset := false
		emitCalls := 0
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			emitCalls++
			if damaged {
				pendingReset = true
			}
		})
		d.resetPending = &pendingReset

		d.push(makePkt(1, 100), 1)
		// Hold 10 packets after gap at seq 2.
		for seq := uint16(3); seq <= 12; seq++ {
			d.push(makePkt(seq, uint32(seq)*400), int64(seq))
		}
		emitCalls = 0
		// skipGap marks seq 3 damaged -> emit sets pendingReset=true -> must abort before seq 4..12!
		d.skipGap(100)
		if emitCalls != 1 {
			t.Fatalf("drainHeld emitted %d units after pendingReset, want 1", emitCalls)
		}
		if d.heldCount != 9 {
			t.Fatalf("heldCount after early abort = %d, want 9 remaining un-drained", d.heldCount)
		}
	})
}

func TestAudioReceiverRingWraparoundAndEarliestArrivalGapTimer(t *testing.T) {
	t.Run("preserves earliest arrival across consecutive gaps", func(t *testing.T) {
		sink := &audioCheckSink{}
		r := &audioReceiver{
			sink:      sink,
			owrdDelay: func() time.Duration { return 0 }, // 18ms reorderWait
		}
		t0 := time.Unix(100, 0)
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 1, timestamp: 480, ssrc: 7, payload: []byte("a1")}, t0)
		// seq 2 lost; seq 3 arrives at +10ms -> heldSince = t0+10ms.
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 3, timestamp: 1440, ssrc: 7, payload: []byte("a3")}, t0.Add(10*time.Millisecond))
		// seq 4 also lost; seq 5 arrives at +20ms.
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 5, timestamp: 2400, ssrc: 7, payload: []byte("a5")}, t0.Add(20*time.Millisecond))

		// At +28ms (10ms + 18ms), seq 2 skips, seq 3 delivers, and heldSince must become t0+20ms (not t0+28ms!).
		r.tick(t0.Add(28 * time.Millisecond))
		if len(sink.packets) != 2 || string(sink.packets[1]) != "a3" || sink.lost[1] != 1 {
			t.Fatalf("after first skip: packets=%q lost=%v", sink.packets, sink.lost)
		}
		wantDeadline := t0.Add(38 * time.Millisecond) // 20ms + 18ms
		if got := r.nextDeadline(); !got.Equal(wantDeadline) {
			t.Fatalf("nextDeadline after second gap = %v, want %v (earliest arrival + 18ms)", got, wantDeadline)
		}
		r.tick(wantDeadline)
		if len(sink.packets) != 3 || string(sink.packets[2]) != "a5" || sink.lost[2] != 1 {
			t.Fatalf("after second skip at 38ms: packets=%q lost=%v", sink.packets, sink.lost)
		}
	})

	t.Run("ring wraparound across 65535 and >64 jump", func(t *testing.T) {
		sink := &audioCheckSink{}
		r := &audioReceiver{sink: sink}
		t0 := time.Unix(100, 0)
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 65534, timestamp: 480, ssrc: 7, payload: []byte("p0")}, t0)
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 1, timestamp: 1920, ssrc: 7, payload: []byte("p3")}, t0)
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 0, timestamp: 1440, ssrc: 7, payload: []byte("p2")}, t0)
		// Duplicate held packet ignored.
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 0, timestamp: 1440, ssrc: 7, payload: []byte("dup")}, t0)
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 65535, timestamp: 960, ssrc: 7, payload: []byte("p1")}, t0)

		want := []string{"p0", "p1", "p2", "p3"}
		if len(sink.packets) != len(want) {
			t.Fatalf("packets len = %d, want %d", len(sink.packets), len(want))
		}
		for i, w := range want {
			if string(sink.packets[i]) != w || sink.lost[i] != 0 {
				t.Fatalf("packet[%d] = (%q, lost=%d), want (%q, 0)", i, sink.packets[i], sink.lost[i], w)
			}
		}

		// Jump > 64 packets cleanly advances without ring collision.
		r.push(rtpPacket{payloadType: payloadTypeAudio, sequence: 200, timestamp: 96000, ssrc: 7, payload: []byte("jump")}, t0)
		if len(sink.packets) != 5 || string(sink.packets[4]) != "jump" || sink.lost[4] != 198 {
			t.Fatalf("after >64 jump: packets=%q lost=%v", sink.packets, sink.lost)
		}
	})
}

func TestDepacketizerKeyframeZeroCopyAndPrecomputedFlags(t *testing.T) {
	var emitted accessUnit
	d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
		if damaged {
			t.Fatal("unexpected damaged unit")
		}
		emitted = unit
	})
	d.takeUnit = func(minCap int) []byte {
		return make([]byte, 0, max(minCap, 64))
	}
	d.noteUnitSize(1024)

	// Push SPS + PPS (routed to paramBuf), then IDR VCL (EOD=1) + trailing suffix SEI (non-VCL).
	sps := []byte{hevcNALSPS << 1, 1, 0xaa}
	pps := []byte{hevcNALPPS << 1, 1, 0xbb}
	idr := make([]byte, 8192)
	idr[0], idr[1], idr[len(idr)-1] = 19<<1, 1, 0x02 // IDR with frameEnd bit set
	sei := []byte{40 << 1, 1, 0x00, 0x00}            // Suffix SEI (type 40 >= 32, EOD bit 0)

	d.push(rtpPacket{payloadType: payloadTypeHEVC, sequence: 1, timestamp: 1000, ssrc: 1, payload: sps}, 1)
	d.push(rtpPacket{payloadType: payloadTypeHEVC, sequence: 2, timestamp: 1000, ssrc: 1, payload: pps}, 2)
	d.push(rtpPacket{payloadType: payloadTypeHEVC, sequence: 3, timestamp: 1000, ssrc: 1, payload: idr}, 3)
	// Capture the backing pointer of d.nalUnits before marker finishes the unit.
	backingBefore := unsafe.SliceData(d.nalUnits)
	d.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 4, timestamp: 1000, ssrc: 1, payload: sei}, 4)

	if unsafe.SliceData(emitted.data) != backingBefore {
		t.Fatal("keyframe with parameter sets copied nalUnits instead of zero-copy handoff")
	}
	if len(emitted.parameterSets) != 2 {
		t.Fatalf("parameterSets len = %d, want 2", len(emitted.parameterSets))
	}
	if d.targetCap != 1024 {
		t.Fatalf("targetCap ratcheted on keyframe: got %d, want 1024", d.targetCap)
	}
	if !emitted.sync || !emitted.frameEnd || !emitted.hasPicture {
		t.Fatalf("precomputed flags = (sync=%v frameEnd=%v hasPicture=%v), want (true, true, true)",
			emitted.sync, emitted.frameEnd, emitted.hasPicture)
	}
}

func TestSRTPReceiverReplayCapAndSentinelErrors(t *testing.T) {
	master := [masterKeyLength]byte{17}
	keys := deriveSessionKeys(master[:], 0)
	receiver := newSRTPReceiver(master[:])

	makeWireROC := func(ssrc uint32, seq uint16, roc uint32) []byte {
		pkt := make([]byte, 16, 16+authTagLength)
		pkt[0], pkt[1] = 0x80, payloadTypeHEVC
		binary.BigEndian.PutUint16(pkt[2:], seq)
		binary.BigEndian.PutUint32(pkt[4:], 24000)
		binary.BigEndian.PutUint32(pkt[8:], ssrc)
		copy(pkt[12:], []byte{19 << 1, 1, 0xaa, 0x02})
		index := uint64(roc)<<16 | uint64(seq)
		keys.xorKeyStream(ssrc, index, pkt[12:])
		return append(pkt, keys.rtpTag(pkt, roc)...)
	}

	// Establish an active SSRC that has wrapped into ROC == 1.
	const activeSSRC = uint32(42)
	if _, err := receiver.unprotect(makeWireROC(activeSSRC, 0xFFF0, 0)); err != nil {
		t.Fatalf("active SSRC initial packet failed: %v", err)
	}
	if _, err := receiver.unprotect(makeWireROC(activeSSRC, 0xFFFF, 0)); err != nil {
		t.Fatalf("active SSRC pre-wrap packet failed: %v", err)
	}
	if _, err := receiver.unprotect(makeWireROC(activeSSRC, 0x0001, 1)); err != nil {
		t.Fatalf("active SSRC ROC=1 wrap packet failed: %v", err)
	}

	// Unprotect packets from > maxTrackedVideoSSRC distinct other SSRCs while
	// activeSSRC remains active: LRU eviction must keep activeSSRC's ROC=1 intact
	// and keep the replays map capped.
	activeSeq := uint16(2)
	for i := uint32(1); i <= maxTrackedVideoSSRC+5; i++ {
		if _, err := receiver.unprotect(makeWireROC(100+i, 1, 0)); err != nil {
			t.Fatalf("unprotect ssrc %d failed: %v", 100+i, err)
		}
		if len(receiver.replays) > maxTrackedVideoSSRC {
			t.Fatalf("replays map grew to %d, exceeds cap %d", len(receiver.replays), maxTrackedVideoSSRC)
		}
		// Keep activeSSRC recently used; it must continue authenticating at ROC == 1.
		if _, err := receiver.unprotect(makeWireROC(activeSSRC, activeSeq, 1)); err != nil {
			t.Fatalf("active SSRC lost ROC=1 after %d other SSRCs: %v", i, err)
		}
		activeSeq++
	}
	if state := receiver.replays[activeSSRC]; state == nil || state.highest>>16 != 1 {
		t.Fatalf("active SSRC state after churn = %+v, want ROC == 1", state)
	}

	// Verify 4-slot SSRC cache works across 4 consecutive bands and replay returns sentinel error.
	for band := uint32(0); band < 4; band++ {
		wire := makeWireROC(1000+band, 1, 0)
		if _, err := receiver.unprotect(bytes.Clone(wire)); err != nil {
			t.Fatalf("band %d first unprotect failed: %v", band, err)
		}
		if _, err := receiver.unprotect(bytes.Clone(wire)); !errors.Is(err, errSRTPReplay) {
			t.Fatalf("band %d replay err = %v, want %v", band, err, errSRTPReplay)
		}
	}

	if _, err := receiver.unprotect([]byte{1, 2, 3}); !errors.Is(err, errSRTPShort) {
		t.Fatalf("short SRTP err = %v, want %v", err, errSRTPShort)
	}
	if _, err := parseRTPHeader([]byte{1, 2, 3}); !errors.Is(err, errRTPShort) {
		t.Fatalf("short RTP err = %v, want %v", err, errRTPShort)
	}
}

func TestVideoAssemblerNextTickDeadlineExtensionAndMonotonicEpoch(t *testing.T) {
	t.Run("nextTick computes exact deadlines and idle returns false", func(t *testing.T) {
		sink := &poolCheckSink{}
		epoch := time.Now().Add(-time.Second)
		clock := &senderClock{}
		clock.observe(1, 24000, int64(time.Second))

		assembler := newVideoAssembler(CodecHEVC, 1, true, sink, clock, func() {})
		assembler.epoch = epoch

		if _, ok := assembler.nextTick(int64(time.Second)); ok {
			t.Fatal("fresh idle assembler reported pending tick")
		}

		// Push complete frame 1 (seq 1) and frame 2 (seq 2) so framePeriod is known.
		t1 := int64(time.Second + 10*time.Millisecond)
		t2 := int64(time.Second + 26*time.Millisecond)
		assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 1, timestamp: 24000, ssrc: 1, payload: []byte{19 << 1, 1, 1, 0x02}}, t1)
		assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 2, timestamp: 24400, ssrc: 1, payload: []byte{1 << 1, 1, 2, 0x02}}, t2)

		// After complete in-order frames with immediatePlayout=true, nextTick must be idle (false).
		if dl, ok := assembler.nextTick(t2); ok {
			t.Fatalf("idle assembler after complete frames returned nextTick=(%d, true)", dl)
		}

		// Create a reorder gap (skip seq 3, push seq 4): without a strictly newer
		// frame timestamp beyond the lowest held packet, nextTick is maxReorderWait (220ms).
		t3 := t2 + int64(16*time.Millisecond)
		assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 4, timestamp: 24800, ssrc: 1, payload: []byte{1 << 1, 1, 4, 0x02}}, t3)
		dl, ok := assembler.nextTick(t3)
		wantMax := t3 + int64(maxReorderWait)
		if !ok || dl != wantMax {
			t.Fatalf("single held gap nextTick = (%d, %v), want (%d, true)", dl, ok, wantMax)
		}
		// Push strictly newer frame seq 5 (ts 25200): nextTick tightens to the clean single-band floor (45ms).
		assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 5, timestamp: 25200, ssrc: 1, payload: []byte{1 << 1, 1, 5, 0x02}}, t3+int64(time.Millisecond))
		dl, ok = assembler.nextTick(t3 + int64(time.Millisecond))
		wantNewer := t3 + int64(minAdaptiveSingleBandReorderWait)
		if !ok || dl != wantNewer {
			t.Fatalf("newer-frame reorder gap nextTick = (%d, %v), want (%d, true)", dl, ok, wantNewer)
		}

		// Late packet increments assembler.late incrementally.
		assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 1, timestamp: 24000, ssrc: 1, payload: []byte{1 << 1, 1, 1, 0x02}}, t3)
		if assembler.latePackets() != 1 {
			t.Fatalf("latePackets() = %d, want 1", assembler.latePackets())
		}

		// Close the gap -> back to idle (no tick).
		assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: 3, timestamp: 24600, ssrc: 1, payload: []byte{1 << 1, 1, 3, 0x02}}, t3+int64(time.Millisecond))
		if dl, ok := assembler.nextTick(t3 + int64(time.Millisecond)); ok {
			t.Fatalf("assembler after gap closed returned nextTick=(%d, true)", dl)
		}

		// Verify monotonic epoch conversion produces exact timestamps.
		if got := assembler.toTime(t1); !got.Equal(epoch.Add(time.Duration(t1))) {
			t.Fatalf("toTime(t1) = %v, want %v", got, epoch.Add(time.Duration(t1)))
		}
	})

	t.Run("updateReadDeadline extends active deadline on active to idle transition", func(t *testing.T) {
		server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer server.Close()
		conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()

		t0 := time.Now()
		var current time.Time
		// Arm short active deadline (now + 10ms).
		updateReadDeadline(conn, &current, t0, t0.Add(receiveTick), true)
		if !current.Equal(t0.Add(receiveTick)) {
			t.Fatalf("active deadline = %v, want %v", current, t0.Add(receiveTick))
		}
		// Transition to idle 1ms later: must extend deadline to now + idleReceiveTick (100ms).
		t1 := t0.Add(time.Millisecond)
		updateReadDeadline(conn, &current, t1, time.Time{}, false)
		if !current.Equal(t1.Add(idleReceiveTick)) {
			t.Fatalf("active->idle did not extend deadline: got %v, want %v", current, t1.Add(idleReceiveTick))
		}
	})

	t.Run("atomic Video stats are race-free under concurrent Stats reads", func(t *testing.T) {
		s := NewStream(StreamConfig{})
		assembler := newVideoAssembler(CodecHEVC, 1, true, &poolCheckSink{}, &senderClock{}, func() {})
		video := &leg{sources: make(map[uint32]*receptionStats)}
		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 100 {
				_ = s.Stats()
			}
		}()
		now := time.Now()
		for i := range 100 {
			assembler.push(rtpPacket{marker: true, payloadType: payloadTypeHEVC, sequence: uint16(i + 1), timestamp: uint32(i * 400), ssrc: 1, payload: []byte{19 << 1, 1, byte(i), 0x02}}, s.monoNano(now))
			s.finishVideoCycle(video, assembler, nil, 0, now)
		}
		wg.Wait()
		stats := s.Stats()
		if stats.VideoFrames != 100 || stats.VideoAccessUnits != 100 {
			t.Fatalf("atomic video stats = (frames=%d, units=%d), want (100, 100)", stats.VideoFrames, stats.VideoAccessUnits)
		}
	})
}

func TestStreamSilenceDetectsRTCPSROnlyBlackholeAndExpectRestartTimeout(t *testing.T) {
	t.Run("RTCP SR without any video RTP triggers silence timeout after restartLimit", func(t *testing.T) {
		sink := streamTestSink{stopped: make(chan error, 1)}
		restarts := 0
		stream := NewStream(StreamConfig{
			Offer: &Offer{},
			Sink:  sink,
			Restart: func() bool {
				restarts++
				return true
			},
		})
		now := time.Unix(500, 0)
		video := &leg{heardSenderReport: true, lastHeardAt: now}
		video.heard.Store(true)
		stream.video = video
		stream.answeredAt = now.Add(-(restartLimit + time.Second))

		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("should trigger first restart rather than stop immediately")
		}
		if restarts != 1 {
			t.Fatalf("expected RTCP-SR-only blackhole with 0 video RTP to trigger restart, got restarts=%d", restarts)
		}
	})

	t.Run("ExpectRestart without restartedAt expires after restartReconfigureLimit", func(t *testing.T) {
		sink := streamTestSink{stopped: make(chan error, 1)}
		restarts := 0
		stream := NewStream(StreamConfig{
			Offer: &Offer{},
			Sink:  sink,
			Restart: func() bool {
				restarts++
				return true
			},
		})
		now := time.Unix(600, 0)
		video := &leg{lastHeardAt: now.Add(-time.Minute)}
		stream.video = video
		stream.answeredAt = now.Add(-(restartLimit + time.Second))
		stream.ExpectRestart()

		// Within restartReconfigureLimit, ExpectRestart suppresses silence timeout.
		if stream.checkVideoSilence(video, nil, now) {
			t.Fatal("unexpected stop while within ExpectRestart window")
		}
		if restarts != 0 {
			t.Fatalf("expected 0 restarts while within ExpectRestart window, got %d", restarts)
		}
		// Past restartReconfigureLimit, ExpectRestart auto-clears and silence recovery resumes.
		if stream.checkVideoSilence(video, nil, now.Add(restartReconfigureLimit+time.Millisecond)) {
			t.Fatal("should trigger first restart rather than immediate stop")
		}
		if restarts != 1 {
			t.Fatalf("expected ExpectRestart timeout to resume silence recovery, got restarts=%d", restarts)
		}
	})
}
