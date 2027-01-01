package filecopy

import (
	"context"
	"math"
	"sync"
	"sync/atomic"
	"time"
)

const (
	pacerInitialCapBytesPerSec = 2 << 20   // 2 MiB/s initial congestion cap
	pacerFloorCapBytesPerSec   = 512 << 10 // 512 KiB/s minimum floor cap
	pacerUnlimitedThresholdBPS = 32 << 20  // >= 32 MiB/s resets cap back to 0 (unlimited)
	pacerHalveCooldown         = 500 * time.Millisecond
	pacerCalmHoldDuration      = 2 * time.Second
	pacerRecoveryFactorPerSec  = 1.5
)

// TransferPacer dynamically paces file-transfer uploads so active transfers yield
// bandwidth to real-time media whenever congestion is observed.
//
// In the uncongested state (rate limit == 0), Wait takes a lock-free atomic fast
// path with zero allocations and zero sleeps.
type TransferPacer struct {
	fastCap atomic.Int64 // bytes/sec mirror; 0 == unlimited fast path

	mu             sync.Mutex
	nowFunc        func() time.Time
	capBPS         float64
	lastCongestion time.Time
	lastStepDown   time.Time
	lastRecovery   time.Time
	tokens         float64
	lastRefill     time.Time
}

// NewTransferPacer creates an uncongested (unlimited) TransferPacer.
func NewTransferPacer() *TransferPacer {
	return newTransferPacer(time.Now)
}

func newTransferPacer(nowFunc func() time.Time) *TransferPacer {
	if nowFunc == nil {
		nowFunc = time.Now
	}
	return &TransferPacer{
		nowFunc: nowFunc,
	}
}

func (p *TransferPacer) now() time.Time {
	if p.nowFunc != nil {
		return p.nowFunc()
	}
	return time.Now()
}

// NoteCongestion signals a media-stream congestion event at timestamp now.
//   - From unlimited (0): immediately engages a 2 MiB/s cap.
//   - While capped: if at least 500ms has elapsed since the previous cap step-down,
//     halves the cap down to the 512 KiB/s floor.
//   - Always resets the 2s calm-hold recovery timer.
func (p *TransferPacer) NoteCongestion(now time.Time) {
	if p == nil {
		return
	}
	if now.IsZero() {
		now = p.now()
	}

	p.mu.Lock()
	defer p.mu.Unlock()

	p.advanceRecoveryLocked(now)
	p.lastCongestion = now
	p.lastRecovery = time.Time{}

	if p.capBPS == 0 {
		p.capBPS = pacerInitialCapBytesPerSec
		p.lastStepDown = now
		p.lastRefill = now
		p.tokens = 0
		p.fastCap.Store(pacerInitialCapBytesPerSec)
		return
	}

	if now.Sub(p.lastStepDown) >= pacerHalveCooldown {
		next := p.capBPS / 2.0
		if next < pacerFloorCapBytesPerSec {
			next = pacerFloorCapBytesPerSec
		}
		p.capBPS = next
		p.lastStepDown = now
		burst := p.maxBurstLocked(chunkSize)
		if p.tokens > burst {
			p.tokens = burst
		}
		p.fastCap.Store(int64(math.Round(p.capBPS)))
	}
}

// RateLimit returns the active rate cap in bytes/sec at timestamp now (0 = unlimited).
func (p *TransferPacer) RateLimit(now time.Time) int64 {
	if p == nil {
		return 0
	}
	if p.fastCap.Load() == 0 {
		return 0
	}
	if now.IsZero() {
		now = p.now()
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.advanceRecoveryLocked(now)
	if p.capBPS == 0 {
		return 0
	}
	return int64(math.Round(p.capBPS))
}

// CurrentRateLimit returns the active rate cap in bytes/sec (0 = unlimited).
func (p *TransferPacer) CurrentRateLimit() int64 {
	if p == nil {
		return 0
	}
	return p.RateLimit(p.now())
}

// Wait paces a transfer chunk of size bytes against the active token bucket.
// When uncongested (cap == 0), Wait returns immediately with zero locks or sleeps.
// Cancels cleanly and returns ctx.Err() if ctx is canceled while waiting.
func (p *TransferPacer) Wait(ctx context.Context, bytes int) error {
	if p == nil || bytes <= 0 || p.fastCap.Load() == 0 {
		return nil
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	waitDur := p.reserve(p.now(), bytes)
	if waitDur <= 0 {
		return nil
	}

	timer := time.NewTimer(waitDur)
	select {
	case <-ctx.Done():
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		p.refund(bytes)
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

func (p *TransferPacer) reserve(now time.Time, bytes int) time.Duration {
	p.mu.Lock()
	defer p.mu.Unlock()

	p.advanceRecoveryLocked(now)
	if p.capBPS == 0 {
		return 0
	}

	if p.lastRefill.IsZero() || now.Before(p.lastRefill) {
		p.lastRefill = now
	} else if elapsed := now.Sub(p.lastRefill).Seconds(); elapsed > 0 {
		p.tokens += elapsed * p.capBPS
		burst := p.maxBurstLocked(bytes)
		if p.tokens > burst {
			p.tokens = burst
		}
		p.lastRefill = now
	}

	p.tokens -= float64(bytes)
	if p.tokens >= 0 {
		return 0
	}

	deficit := -p.tokens
	return time.Duration(deficit / p.capBPS * float64(time.Second))
}

func (p *TransferPacer) refund(bytes int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.capBPS == 0 {
		return
	}
	p.tokens += float64(bytes)
	burst := p.maxBurstLocked(bytes)
	if p.tokens > burst {
		p.tokens = burst
	}
}

func (p *TransferPacer) maxBurstLocked(chunkBytes int) float64 {
	burst := p.capBPS * 0.1
	if float64(chunkBytes) > burst {
		burst = float64(chunkBytes)
	}
	return burst
}

func (p *TransferPacer) advanceRecoveryLocked(now time.Time) {
	if p.capBPS == 0 || p.lastCongestion.IsZero() {
		return
	}
	calmEnd := p.lastCongestion.Add(pacerCalmHoldDuration)
	if !now.After(calmEnd) {
		return
	}
	from := calmEnd
	if p.lastRecovery.After(from) {
		from = p.lastRecovery
	}
	dt := now.Sub(from).Seconds()
	if dt <= 0 {
		return
	}

	next := p.capBPS * math.Pow(pacerRecoveryFactorPerSec, dt)
	p.lastRecovery = now
	if next >= pacerUnlimitedThresholdBPS {
		p.capBPS = 0
		p.tokens = 0
		p.lastRefill = time.Time{}
		p.lastRecovery = time.Time{}
		p.fastCap.Store(0)
		return
	}
	p.capBPS = next
	p.fastCap.Store(int64(math.Round(p.capBPS)))
}
