package relay

import (
	"slices"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// DefaultRTXMaxAge bounds sender retransmission history to 250ms.
	DefaultRTXMaxAge = 250 * time.Millisecond
	// DefaultRTXCapacity is the power-of-two packet capacity of the sender ring buffer.
	DefaultRTXCapacity = 4096
	// DefaultRTXMaxRetries bounds RTX retransmissions per packet.
	DefaultRTXMaxRetries = 2

	// DefaultReorderGrace is the smart receiver reorder grace timer (3-6ms target).
	DefaultReorderGrace = 4 * time.Millisecond
	// DefaultFECWaitGrace gives in-flight FEC parity packets and the 3ms FEC
	// reorder grace window time to recover before firing a NACK (6ms total).
	DefaultFECWaitGrace = 6 * time.Millisecond
	// DefaultMaxGapAge declares a missing packet unrecovered after 220ms.
	DefaultMaxGapAge = 220 * time.Millisecond
	// DefaultMaxNACKRetries bounds NACK attempts per missing sequence.
	DefaultMaxNACKRetries = 2
	// MinNACKCooldown / MaxNACKCooldown clamp RTT-paced NACK retries: clamp(0.65*rtt, 10ms, 60ms).
	MinNACKCooldown     = 10 * time.Millisecond
	MaxNACKCooldown     = 60 * time.Millisecond
	defaultNACKCooldown = 18 * time.Millisecond
	// maxGapInsert caps per-packet gap creation against malformed sequence jumps.
	maxGapInsert = 256
)

type rtxSlot struct {
	occupied  bool
	epoch     uint64
	header    Header
	payload   []byte
	sentAt    time.Time
	rtxCount  uint8
	lastRTXAt time.Time
}

// RTXBuffer is a sender-side ring buffer bounded by both packet count (power of 2)
// and wall-clock age (default 250ms), with bounded retries, RTT pacing, and O(1)
// epoch-based cancellation on uplink FIR keyframe requests.
type RTXBuffer struct {
	mu            sync.Mutex
	slots         []rtxSlot
	mask          uint32
	maxAge        time.Duration
	maxRetries    uint8
	epoch         uint64
	activeInEpoch uint64
	newestSentAt  time.Time

	stored      uint64
	hits        uint64
	misses      uint64
	rateLimited uint64
	cancelled   uint64
}

// RTXBufferConfig configures RTXBuffer.
type RTXBufferConfig struct {
	Capacity   int
	MaxAge     time.Duration
	MaxRetries uint8
}

// NewRTXBuffer creates a sender-side RTX ring buffer.
func NewRTXBuffer(cfg RTXBufferConfig) *RTXBuffer {
	capPow2 := DefaultRTXCapacity
	if cfg.Capacity > 0 {
		capPow2 = 1
		for capPow2 < cfg.Capacity {
			capPow2 <<= 1
		}
	}
	maxAge := cfg.MaxAge
	if maxAge <= 0 {
		maxAge = DefaultRTXMaxAge
	}
	maxRetries := cfg.MaxRetries
	if maxRetries == 0 {
		maxRetries = DefaultRTXMaxRetries
	}
	return &RTXBuffer{
		slots:      make([]rtxSlot, capPow2),
		mask:       uint32(capPow2 - 1),
		maxAge:     maxAge,
		maxRetries: maxRetries,
	}
}

// Store records an outgoing TypeData packet for potential retransmission.
func (b *RTXBuffer) Store(h Header, payload []byte, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()

	slot := &b.slots[h.OuterSeq&b.mask]
	if !slot.occupied || slot.epoch != b.epoch {
		b.activeInEpoch++
	}
	slot.occupied = true
	slot.epoch = b.epoch
	slot.header = h
	slot.payload = append(slot.payload[:0], payload...)
	slot.sentAt = now
	slot.rtxCount = 0
	slot.lastRTXAt = time.Time{}
	if b.newestSentAt.IsZero() || now.After(b.newestSentAt) {
		b.newestSentAt = now
	}
	b.stored++
}

// CancelAll invalidates all currently buffered pre-FIR packets in O(1) time
// so stale P-frames are never retransmitted after an uplink FIR keyframe request.
// Returns the number of buffered entries invalidated.
func (b *RTXBuffer) CancelAll() uint64 {
	b.mu.Lock()
	defer b.mu.Unlock()
	n := b.activeInEpoch
	b.epoch++
	b.activeInEpoch = 0
	b.newestSentAt = time.Time{}
	b.cancelled += n
	return n
}

// DropOlderThan invalidates all buffered packets whose age (now - sentAt) is
// at least maxAge, returning the number of dropped entries. Uses an O(1) epoch
// advance when all active entries are stale.
func (b *RTXBuffer) DropOlderThan(now time.Time, maxAge time.Duration) uint64 {
	if maxAge <= 0 {
		return 0
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.activeInEpoch == 0 {
		return 0
	}
	if !b.newestSentAt.IsZero() && now.Sub(b.newestSentAt) >= maxAge {
		n := b.activeInEpoch
		b.epoch++
		b.activeInEpoch = 0
		b.newestSentAt = time.Time{}
		b.cancelled += n
		return n
	}
	var dropped uint64
	for i := range b.slots {
		slot := &b.slots[i]
		if slot.occupied && slot.epoch == b.epoch && now.Sub(slot.sentAt) >= maxAge {
			slot.occupied = false
			dropped++
		}
	}
	if dropped > 0 {
		if dropped >= b.activeInEpoch {
			b.activeInEpoch = 0
			b.newestSentAt = time.Time{}
		} else {
			b.activeInEpoch -= dropped
		}
		b.cancelled += dropped
	}
	return dropped
}

// LookupForRTX retrieves a stored packet for retransmission if it is still within
// MaxAge, under MaxRetries, and satisfies RTT pacing. Returns a copy safe to send.
func (b *RTXBuffer) LookupForRTX(seq uint32, now time.Time, rtt time.Duration) (Header, []byte, bool) {
	return b.LookupForRTXInto(nil, seq, now, rtt)
}

// LookupForRTXInto retrieves a stored packet into dst (appending onto dst[:0])
// to avoid per-retransmission heap allocations on hot paths.
func (b *RTXBuffer) LookupForRTXInto(dst []byte, seq uint32, now time.Time, rtt time.Duration) (Header, []byte, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()

	slot := &b.slots[seq&b.mask]
	if !slot.occupied || slot.epoch != b.epoch || slot.header.OuterSeq != seq {
		b.misses++
		return Header{}, nil, false
	}
	if now.Sub(slot.sentAt) > b.maxAge {
		b.misses++
		return Header{}, nil, false
	}
	if slot.rtxCount >= b.maxRetries {
		b.rateLimited++
		return Header{}, nil, false
	}
	if slot.rtxCount > 0 {
		// Align sender RTX pacing below the receiver's clamp(0.65*rtt, 10ms, 60ms)
		// NACK cooldown so legitimate 2nd NACK retries are never rate-limited.
		pacing := time.Duration(float64(rtt) * 0.55)
		if rtt <= 0 {
			pacing = 10 * time.Millisecond
		}
		if pacing < 8*time.Millisecond {
			pacing = 8 * time.Millisecond
		} else if pacing > 50*time.Millisecond {
			pacing = 50 * time.Millisecond
		}
		if now.Sub(slot.lastRTXAt) < pacing {
			b.rateLimited++
			return Header{}, nil, false
		}
	}

	slot.rtxCount++
	slot.lastRTXAt = now
	b.hits++

	hdr := slot.header
	hdr.Type = TypeRTX
	out := append(dst[:0], slot.payload...)
	return hdr, out, true
}

// Stats returns (stored, hits, misses, rateLimited).
func (b *RTXBuffer) Stats() (stored, hits, misses, rateLimited uint64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.stored, b.hits, b.misses, b.rateLimited
}

// Cancelled returns the cumulative number of entries cancelled via CancelAll.
func (b *RTXBuffer) Cancelled() uint64 {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.cancelled
}

type missingEntry struct {
	seq        uint32
	detectedAt time.Time
	lastNackAt time.Time
	nackCount  uint8
	fecActive  bool
}

// GapDetectorConfig configures receiver-side gap detection and NACK generation.
type GapDetectorConfig struct {
	ReorderGrace time.Duration
	FECWaitGrace time.Duration
	MaxGapAge    time.Duration
	MaxRetries   uint8
}

// GapDetector tracks missing OuterSeq numbers on the receiver, waits for a smart
// reorder/FEC grace interval, emits compact NACKBlocks with RTT-paced bounded
// retries, and reports expired (unrecovered) packets.
type GapDetector struct {
	mu           sync.Mutex
	started      bool
	highestSeq   uint32
	missing      map[uint32]missingEntry
	pendingCount atomic.Int32
	readyBuf     []uint32
	reorderGrace time.Duration
	fecWaitGrace time.Duration
	maxGapAge    time.Duration
	maxRetries   uint8

	totalDetected uint64
	totalResolved uint64
	totalExpired  uint64
	nacksEmitted  uint64
}

// NewGapDetector creates a receiver-side gap detector.
func NewGapDetector(cfg GapDetectorConfig) *GapDetector {
	reorderGrace := cfg.ReorderGrace
	if reorderGrace <= 0 {
		reorderGrace = DefaultReorderGrace
	}
	fecWaitGrace := cfg.FECWaitGrace
	if fecWaitGrace <= 0 {
		fecWaitGrace = DefaultFECWaitGrace
	}
	maxGapAge := cfg.MaxGapAge
	if maxGapAge <= 0 {
		maxGapAge = DefaultMaxGapAge
	}
	maxRetries := cfg.MaxRetries
	if maxRetries == 0 {
		maxRetries = DefaultMaxNACKRetries
	}
	return &GapDetector{
		missing:      make(map[uint32]missingEntry),
		reorderGrace: reorderGrace,
		fecWaitGrace: fecWaitGrace,
		maxGapAge:    maxGapAge,
		maxRetries:   maxRetries,
	}
}

// OnOriginalSeq records an arriving original TypeData packet, resolving it if it
// was pending and creating gap entries for any skipped sequences.
func (g *GapDetector) OnOriginalSeq(seq uint32, now time.Time, fecActive bool, alreadyDelivered func(uint32) bool) {
	g.mu.Lock()
	defer g.mu.Unlock()

	if !g.started {
		g.started = true
		g.highestSeq = seq
		return
	}

	if len(g.missing) > 0 {
		if _, ok := g.missing[seq]; ok {
			delete(g.missing, seq)
			g.pendingCount.Store(int32(len(g.missing)))
			g.totalResolved++
			return
		}
	}

	diff := int32(seq - g.highestSeq)
	if diff <= 0 {
		return
	}

	gap := uint32(diff - 1)
	if gap == 0 {
		g.highestSeq = seq
		return
	}
	start := g.highestSeq + 1
	if gap > maxGapInsert {
		start = seq - maxGapInsert
		gap = maxGapInsert
	}
	for i := uint32(0); i < gap; i++ {
		s := start + i
		if alreadyDelivered != nil && alreadyDelivered(s) {
			continue
		}
		if _, exists := g.missing[s]; !exists {
			g.missing[s] = missingEntry{
				seq:        s,
				detectedAt: now,
				fecActive:  fecActive,
			}
			g.totalDetected++
		}
	}
	g.pendingCount.Store(int32(len(g.missing)))
	g.highestSeq = seq
}

// MarkReceived cancels any pending NACK for seq (called when original, FEC, or RTX delivers seq).
// Returns the timestamp when the gap was first detected if seq was tracked as missing.
func (g *GapDetector) MarkReceived(seq uint32) (detectedAt time.Time, wasMissing bool) {
	if g.pendingCount.Load() == 0 {
		return time.Time{}, false
	}
	g.mu.Lock()
	defer g.mu.Unlock()

	entry, ok := g.missing[seq]
	if !ok {
		return time.Time{}, false
	}
	delete(g.missing, seq)
	g.pendingCount.Store(int32(len(g.missing)))
	g.totalResolved++
	return entry.detectedAt, true
}

// PendingCount returns the current number of unresolved missing sequences.
func (g *GapDetector) PendingCount() int {
	return int(g.pendingCount.Load())
}

// nackCooldown computes the RTT-paced NACK retry interval: clamp(0.65 * rtt, 10ms, 60ms).
func nackCooldown(rtt time.Duration) time.Duration {
	if rtt <= 0 {
		return defaultNACKCooldown
	}
	d := time.Duration(float64(rtt) * 0.65)
	if d < MinNACKCooldown {
		return MinNACKCooldown
	}
	if d > MaxNACKCooldown {
		return MaxNACKCooldown
	}
	return d
}

// PollNACKs inspects pending gaps, expires stale/exhausted gaps, and packs all
// NACK-ready sequences into compact NACKBlocks.
func (g *GapDetector) PollNACKs(now time.Time, rtt time.Duration) (blocks []NACKBlock, newlyExpired int) {
	return g.PollNACKsInto(nil, now, rtt)
}

// PollNACKsInto inspects pending gaps and appends NACK-ready blocks into dst[:0].
func (g *GapDetector) PollNACKsInto(dst []NACKBlock, now time.Time, rtt time.Duration) (blocks []NACKBlock, newlyExpired int) {
	if g.pendingCount.Load() == 0 {
		return nil, 0
	}
	g.mu.Lock()
	defer g.mu.Unlock()

	if len(g.missing) == 0 {
		g.pendingCount.Store(0)
		return nil, 0
	}

	retryInterval := nackCooldown(rtt)
	expireWait := retryInterval
	if rtt > expireWait {
		expireWait = rtt
	}

	// First pass: expire stale/exhausted gaps and collect NACK-ready candidates
	// WITHOUT mutating nackCount or lastNackAt yet, so any candidate truncated by
	// the 64-block wire cap retains its retry budget for the next poll.
	ready := g.readyBuf[:0]
	for seq, entry := range g.missing {
		if now.Sub(entry.detectedAt) > g.maxGapAge ||
			(entry.nackCount >= g.maxRetries && now.Sub(entry.lastNackAt) >= expireWait) {
			delete(g.missing, seq)
			newlyExpired++
			g.totalExpired++
			continue
		}

		grace := g.reorderGrace
		if entry.fecActive && g.fecWaitGrace > grace {
			grace = g.fecWaitGrace
		}

		if entry.nackCount == 0 {
			if now.Sub(entry.detectedAt) >= grace {
				ready = append(ready, seq)
			}
		} else if entry.nackCount < g.maxRetries {
			if now.Sub(entry.lastNackAt) >= retryInterval {
				ready = append(ready, seq)
			}
		}
	}
	if newlyExpired > 0 {
		g.pendingCount.Store(int32(len(g.missing)))
	}
	g.readyBuf = ready

	if len(ready) == 0 {
		return nil, newlyExpired
	}

	// Sort ready sequences in wrap-safe order relative to highestSeq.
	anchor := g.highestSeq - 16384
	slices.SortFunc(ready, func(a, b uint32) int {
		da := int32(a - anchor)
		db := int32(b - anchor)
		if da < db {
			return -1
		}
		if da > db {
			return 1
		}
		return 0
	})

	// Enforce the MaxNACKBlocks (64) wire cap FIRST.
	blocks = packNACKBlocksInto(dst[:0], ready)

	// ONLY increment nackCount and update lastNackAt for sequences ACTUALLY
	// included in the emitted wire NACK blocks.
	var emitted uint64
	markEmitted := func(seq uint32) {
		if entry, ok := g.missing[seq]; ok {
			entry.nackCount++
			entry.lastNackAt = now
			g.missing[seq] = entry
			emitted++
		}
	}
	for _, b := range blocks {
		markEmitted(b.BaseSeq)
		mask := b.Bitmask
		for i := uint32(0); mask != 0 && i < 64; i++ {
			if mask&1 != 0 {
				markEmitted(b.BaseSeq + 1 + i)
			}
			mask >>= 1
		}
	}
	g.nacksEmitted += emitted
	return blocks, newlyExpired
}

// DrainRemaining expires all remaining unresolved gaps at stream end and returns their count.
func (g *GapDetector) DrainRemaining() int {
	g.mu.Lock()
	defer g.mu.Unlock()
	n := len(g.missing)
	if n > 0 {
		clear(g.missing)
		g.pendingCount.Store(0)
		g.totalExpired += uint64(n)
	}
	return n
}

// PackNACKBlocks compresses a wrap-sorted list of missing sequence numbers into
// compact 12-byte NACKBlocks (each covering up to 65 sequences).
func PackNACKBlocks(sortedSeqs []uint32) []NACKBlock {
	return packNACKBlocksInto(nil, sortedSeqs)
}

func packNACKBlocksInto(dst []NACKBlock, sortedSeqs []uint32) []NACKBlock {
	if len(sortedSeqs) == 0 {
		return nil
	}
	blocks := dst
	if blocks == nil {
		blocks = make([]NACKBlock, 0, 4)
	}
	cur := NACKBlock{BaseSeq: sortedSeqs[0]}
	for _, seq := range sortedSeqs[1:] {
		delta := seq - cur.BaseSeq
		if delta == 0 {
			continue
		}
		if delta >= 1 && delta <= 64 {
			cur.Bitmask |= uint64(1) << (delta - 1)
		} else {
			blocks = append(blocks, cur)
			if len(blocks) >= MaxNACKBlocks {
				return blocks
			}
			cur = NACKBlock{BaseSeq: seq}
		}
	}
	if len(blocks) < MaxNACKBlocks {
		blocks = append(blocks, cur)
	}
	return blocks
}

// ExpandNACKBlocks expands NACKBlocks back into individual missing OuterSeq values.
func ExpandNACKBlocks(blocks []NACKBlock) []uint32 {
	if len(blocks) == 0 {
		return nil
	}
	out := make([]uint32, 0, len(blocks)*4)
	for _, b := range blocks {
		out = append(out, b.BaseSeq)
		mask := b.Bitmask
		for i := uint32(0); mask != 0 && i < 64; i++ {
			if mask&1 != 0 {
				out = append(out, b.BaseSeq+1+i)
			}
			mask >>= 1
		}
	}
	return out
}
