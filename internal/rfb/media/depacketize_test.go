package media

import "testing"

func TestDepacketizerNonVCLLossPreservesCompletePicture(t *testing.T) {
	t.Run("HEVC trailing non-VCL lost with giveUp emits undamaged", func(t *testing.T) {
		var units []accessUnit
		var damagedFlags []bool
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			units = append(units, unit)
			damagedFlags = append(damagedFlags, damaged)
		})

		// Complete VCL IDR with EOD=1 (bit 1 of last byte), marker=false (trailing SEI follows on wire).
		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeHEVC,
			sequence:    10,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{19 << 1, 1, 0xaa, 0x02},
		}, 1)

		// Trailing suffix SEI packet (seq 11, marker=true) lost; stall timeout calls giveUp.
		d.giveUp(50)

		if len(units) != 1 || damagedFlags[0] {
			t.Fatalf("expected 1 undamaged unit on trailing non-VCL giveUp, got units=%d damaged=%v", len(units), damagedFlags)
		}
		if !units[0].hasPicture || !units[0].frameEnd || !units[0].sync {
			t.Fatalf("unexpected unit flags: %+v", units[0])
		}
	})

	t.Run("HEVC trailing non-VCL lost before next frame preserves both frames", func(t *testing.T) {
		var units []accessUnit
		var damagedFlags []bool
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			units = append(units, unit)
			damagedFlags = append(damagedFlags, damaged)
		})

		// Frame 1 VCL complete (EOD=1), marker=false.
		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeHEVC,
			sequence:    10,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{19 << 1, 1, 0xaa, 0x02},
		}, 1)
		// Seq 11 (trailing suffix SEI with marker=true) lost.
		// Frame 2 (seq 12, ts=1400, marker=true) arrives and is held.
		d.push(rtpPacket{
			marker:      true,
			payloadType: payloadTypeHEVC,
			sequence:    12,
			timestamp:   1400,
			ssrc:        1,
			payload:     []byte{1 << 1, 1, 0xbb, 0x02},
		}, 2)

		d.skipGap(50)

		if len(units) != 2 {
			t.Fatalf("expected 2 units, got %d (damaged=%v)", len(units), damagedFlags)
		}
		if damagedFlags[0] || damagedFlags[1] {
			t.Fatalf("expected both frames undamaged when single trailing non-VCL packet lost, got damaged=%v", damagedFlags)
		}
	})

	t.Run("HEVC multi-packet gap after EOD preserves frame 1 but marks frame 2 damaged", func(t *testing.T) {
		var damagedFlags []bool
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			damagedFlags = append(damagedFlags, damaged)
		})

		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeHEVC,
			sequence:    10,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{19 << 1, 1, 0xaa, 0x02},
		}, 1)
		// Seq 11 AND seq 12 lost; seq 13 is second packet of frame 2.
		d.push(rtpPacket{
			marker:      true,
			payloadType: payloadTypeHEVC,
			sequence:    13,
			timestamp:   1400,
			ssrc:        1,
			payload:     []byte{1 << 1, 1, 0xbb, 0x02},
		}, 2)

		d.skipGap(50)

		if len(damagedFlags) != 2 || damagedFlags[0] || !damagedFlags[1] {
			t.Fatalf("expected [false, true] damaged flags, got %v", damagedFlags)
		}
	})

	t.Run("HEVC incomplete VCL (EOD=0) still marked damaged", func(t *testing.T) {
		var damagedFlags []bool
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			damagedFlags = append(damagedFlags, damaged)
		})

		// VCL slice without EOD bit (0x00) -> picture NOT complete!
		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeHEVC,
			sequence:    10,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{1 << 1, 1, 0xaa, 0x00},
		}, 1)
		d.giveUp(50)

		if len(damagedFlags) != 1 || !damagedFlags[0] {
			t.Fatalf("expected incomplete VCL to be marked damaged, got %v", damagedFlags)
		}
	})

	t.Run("HEVC fragmented suffix SEI loss and orphaned continuation preserve frame", func(t *testing.T) {
		var units []accessUnit
		var damagedFlags []bool
		d := newSSRCDepacketizer(CodecHEVC, false, 1, func(unit accessUnit, damaged bool) {
			units = append(units, unit)
			damagedFlags = append(damagedFlags, damaged)
		})

		// Complete VCL IDR (EOD=1).
		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeHEVC,
			sequence:    10,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{19 << 1, 1, 0xaa, 0x02},
		}, 1)
		// Start of fragmented suffix SEI (type 49 FU, start=1, fuType=40 SUFFIX_SEI) -> seq 11.
		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeHEVC,
			sequence:    11,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{hevcNALFragment << 1, 1, 0x80 | hevcNALSuffixSEI, 0x11, 0x22},
		}, 2)
		// Seq 12 (middle SEI fragment) lost; seq 13 (end of suffix SEI, marker=true) held.
		d.push(rtpPacket{
			marker:      true,
			payloadType: payloadTypeHEVC,
			sequence:    13,
			timestamp:   1000,
			ssrc:        1,
			payload:     []byte{hevcNALFragment << 1, 1, 0x40 | hevcNALSuffixSEI, 0x33, 0x44},
		}, 3)

		d.skipGap(50)

		if len(units) != 1 || damagedFlags[0] {
			t.Fatalf("expected intact frame when fragmented suffix SEI lost, got units=%d damaged=%v", len(units), damagedFlags)
		}
	})

	t.Run("H.264 trailing SEI/Filler/AUD loss preserves complete frame", func(t *testing.T) {
		var units []accessUnit
		var damagedFlags []bool
		d := newSSRCDepacketizer(CodecH264, false, 1, func(unit accessUnit, damaged bool) {
			units = append(units, unit)
			damagedFlags = append(damagedFlags, damaged)
		})

		// Complete H.264 IDR (NAL type 5) with EOD=1 (0x02), marker=false.
		d.push(rtpPacket{
			marker:      false,
			payloadType: payloadTypeH264,
			sequence:    20,
			timestamp:   2000,
			ssrc:        1,
			payload:     []byte{0x65, 0xaa, 0x02},
		}, 1)
		// Seq 21 (SEI/Filler) lost; seq 22 (AUD with marker=true, same ts) arrives.
		d.push(rtpPacket{
			marker:      true,
			payloadType: payloadTypeH264,
			sequence:    22,
			timestamp:   2000,
			ssrc:        1,
			payload:     []byte{h264NALAUD, 0x10},
		}, 2)

		d.skipGap(50)

		if len(units) != 1 || damagedFlags[0] {
			t.Fatalf("expected intact H.264 frame when trailing non-VCL lost, got units=%d damaged=%v", len(units), damagedFlags)
		}
	})
}
