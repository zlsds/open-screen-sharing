package relay

import "sync"

const (
	// DedupWindowWords and DedupWindowSize match internal/rfb/media/srtp.go (64 * 64 = 4096).
	DedupWindowWords = 64
	DedupWindowSize  = DedupWindowWords * 64
)

// DedupWindow implements a strict 4096-packet sliding bitmap replay/dedup filter
// over 32-bit wrapping OuterSeq values. Every OuterSeq is accepted at most once
// regardless of whether the original Data packet, FEC-reconstructed packet, or
// RTX copy arrives first or concurrently.
type DedupWindow struct {
	mu                sync.Mutex
	started           bool
	highest           uint32
	window            [DedupWindowWords]uint64
	accepted          uint64
	duplicatesBlocked uint64
	staleBlocked      uint64
}

// NewDedupWindow creates an empty 4096-packet deduplication window.
func NewDedupWindow() *DedupWindow {
	return &DedupWindow{}
}

// TryAccept atomically checks whether seq has never been delivered and marks it
// as delivered. Returns true if seq should be forwarded to the upper SRTP layer,
// or false if it is a duplicate or older than the 4096-packet window.
func (w *DedupWindow) TryAccept(seq uint32) bool {
	w.mu.Lock()
	defer w.mu.Unlock()

	if !w.started {
		w.started = true
		w.highest = seq
		w.window[(seq>>6)&(DedupWindowWords-1)] |= uint64(1) << (seq & 63)
		w.accepted++
		return true
	}

	diff := int32(seq - w.highest)
	if diff > 0 {
		shift := uint32(diff)
		if shift >= DedupWindowSize {
			clear(w.window[:])
		} else if shift > 1 {
			w.clearGap(w.highest+1, shift-1)
		}
		w.highest = seq
		w.window[(seq>>6)&(DedupWindowWords-1)] |= uint64(1) << (seq & 63)
		w.accepted++
		return true
	}

	distance := uint32(-diff)
	if distance >= DedupWindowSize {
		w.staleBlocked++
		w.duplicatesBlocked++
		return false
	}

	wordIdx := (seq >> 6) & (DedupWindowWords - 1)
	bit := uint64(1) << (seq & 63)
	if w.window[wordIdx]&bit != 0 {
		w.duplicatesBlocked++
		return false
	}
	w.window[wordIdx] |= bit
	w.accepted++
	return true
}

// HasSeen reports whether seq is already marked delivered (or is older than the window).
func (w *DedupWindow) HasSeen(seq uint32) bool {
	w.mu.Lock()
	defer w.mu.Unlock()

	if !w.started {
		return false
	}
	diff := int32(seq - w.highest)
	if diff > 0 {
		return false
	}
	distance := uint32(-diff)
	if distance >= DedupWindowSize {
		return true
	}
	return w.window[(seq>>6)&(DedupWindowWords-1)]&(uint64(1)<<(seq&63)) != 0
}

// Stats returns (accepted, duplicatesBlocked, staleBlocked).
func (w *DedupWindow) Stats() (accepted, duplicatesBlocked, staleBlocked uint64) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.accepted, w.duplicatesBlocked, w.staleBlocked
}

func (w *DedupWindow) clearGap(first uint32, count uint32) {
	pos := first
	rem := count
	for rem > 0 {
		bitOff := pos & 63
		wordIdx := (pos >> 6) & (DedupWindowWords - 1)
		take := 64 - bitOff
		if take > rem {
			take = rem
		}
		var mask uint64
		if take == 64 {
			mask = ^uint64(0)
		} else {
			mask = ((uint64(1) << take) - 1) << bitOff
		}
		w.window[wordIdx] &^= mask
		pos += take
		rem -= take
	}
}
