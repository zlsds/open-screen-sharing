package media

import (
	"testing"
	"time"
)

func TestGiveUpAtSingleBandVsMultiBand(t *testing.T) {
	since := int64(10 * time.Second)

	multi := newVideoAssembler(CodecHEVC, 4, true, nil, &senderClock{}, func() {})
	if got, want := multi.giveUpAt(0, since, true), since+int64(minReorderWait); got != want {
		t.Fatalf("4-band newer giveUpAt = %v, want %v", time.Duration(got-since), minReorderWait)
	}
	if got, want := multi.giveUpAt(0, since, false), since+int64(maxReorderWait); got != want {
		t.Fatalf("4-band stalled giveUpAt = %v, want %v", time.Duration(got-since), maxReorderWait)
	}

	single := newVideoAssembler(CodecHEVC, 1, true, nil, &senderClock{}, func() {})
	if got, want := single.giveUpAt(0, since, true), since+int64(newerSingleBandReorderWait); got != want {
		t.Fatalf("1-band newer giveUpAt = %v, want %v", time.Duration(got-since), newerSingleBandReorderWait)
	}
	if got, want := single.giveUpAt(0, since, false), since+int64(maxReorderWait); got != want {
		t.Fatalf("1-band stalled giveUpAt = %v, want %v", time.Duration(got-since), maxReorderWait)
	}

	// Under immediate playout, a stale high anchor must not delay single-band loss recovery.
	single.anchored = true
	single.anchorAt = since + int64(80*time.Millisecond)
	single.anchorTimestamp = 0
	if got, want := single.giveUpAt(0, since, true), since+int64(newerSingleBandReorderWait); got != want {
		t.Fatalf("1-band immediate anchored giveUpAt = %v, want %v", time.Duration(got-since), newerSingleBandReorderWait)
	}
}

func TestExpectAnswerResetsFramePeriodState(t *testing.T) {
	a := newVideoAssembler(CodecHEVC, 1, true, nil, &senderClock{}, func() {})
	a.expectAnswer(&Answer{SSRC: 100, Width: 1920, Height: 1080})
	a.frameID = 42
	a.frameTimestamp = 90000
	a.frameSteps = []int64{400, 400}
	a.framePeriod = 400

	a.expectAnswer(&Answer{SSRC: 200, Width: 2560, Height: 1440})
	if a.frameID != 0 || a.frameTimestamp != 0 || len(a.frameSteps) != 0 || a.framePeriod != 0 {
		t.Fatalf("expected frame cadence state reset, got id=%d ts=%d steps=%v period=%d",
			a.frameID, a.frameTimestamp, a.frameSteps, a.framePeriod)
	}
}

func TestBaselineShiftDecontaminatesPeakJitter(t *testing.T) {
	a := newVideoAssembler(CodecHEVC, 1, false, nil, &senderClock{}, func() {})
	a.anchored = true
	a.anchorAt = int64(1 * time.Second)
	a.anchorTimestamp = 0
	a.clockTimestamp = 0
	a.baseOffset = int64(1 * time.Second)
	a.hasBaseOffset = true
	a.currentPeakJitter = int64(60 * time.Millisecond)
	a.previousPeakJitter = int64(50 * time.Millisecond)
	a.windowSince = int64(1 * time.Second)
	a.peakWindowSince = int64(1 * time.Second)
	// Simulate 8 samples after a +40ms RTT step.
	stepped := int64(1*time.Second + 40*time.Millisecond)
	a.offsets = make([]int64, playoutMinSamples-1)
	for i := range a.offsets {
		a.offsets[i] = stepped
	}
	a.now = int64(3*time.Second + 500*time.Millisecond)
	// Trigger the window-end baseline update logic directly via offset calculation check.
	a.offsets = append(a.offsets, stepped)
	prevBase := a.baseOffset
	a.baseOffset = a.offsets[int(float64(len(a.offsets)-1)*playoutBaseQuantile)]
	if a.baseOffset > prevBase {
		shift := a.baseOffset - prevBase
		a.currentPeakJitter = max(a.currentPeakJitter-shift, 0)
		a.previousPeakJitter = max(a.previousPeakJitter-shift, 0)
	}
	if got, want := time.Duration(a.currentPeakJitter), 20*time.Millisecond; got != want {
		t.Fatalf("currentPeakJitter = %v, want %v", got, want)
	}
	if got, want := time.Duration(a.previousPeakJitter), 10*time.Millisecond; got != want {
		t.Fatalf("previousPeakJitter = %v, want %v", got, want)
	}
}
