package mvs

import "testing"

func TestReadACRiceCorruptZeroRunBounded(t *testing.T) {
	// Construct a stream where:
	// - First 6 bits = 0 01 1 11 (MSB=0 -> non-large; bits 62..61 = 01 -> case 1;
	//   bit 60 = 1 -> zero-run; bits 59..58 = 11 -> first=3 -> extension loop!)
	// - Followed by 64 KiB of 0xFF (all 1s -> extension=7 forever if unbounded).
	data := make([]byte, 64<<10)
	for i := range data {
		data[i] = 0xFF
	}
	// Top 6 bits = 001111 (0x3C << 2 = 0x3C? Wait: 0b0011_1111 = 0x3F).
	// Verify bit layout:
	// bit 63: 0 (not >=1 branch)
	// bits 62..61: 01 (case 1)
	// bit 60: 1 (zero-run, not EOB)
	// bits 59..58: 11 (first == 3)
	// bits 57..56: 11 (first 2 bits of extension)
	data[0] = 0b0011_1111

	r := bitReader{data: data}
	var coeffs block
	readACRice(&r, &coeffs, 10)
	if !r.invalid {
		t.Fatal("expected r.invalid = true on corrupt oversized zero-run")
	}
	// Verify it stopped after at most ~10 extensions (~36 bits = 5 bytes), not scanning 64 KiB!
	if r.position > 32 {
		t.Fatalf("readACRice scanned %d bytes of corrupt 0xFF stream, want bounded <= 32", r.position)
	}
}
