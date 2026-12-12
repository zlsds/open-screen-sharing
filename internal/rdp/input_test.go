package rdp

import (
	"bytes"
	"encoding/binary"
	"log/slog"
	"testing"
	"time"
)

func TestEncodeFastPathInputShortAndLong(t *testing.T) {
	short := encodeFastPathInput([]inputEvent{
		{kind: inputMouse, flags: pointerMove, a: 100, b: 200},
	})
	wantShort := []byte{
		1 << fastPathInputCountShift,
		9,
		fastPathInputMouse << fastPathInputCodeShift,
		0x00, 0x08,
		100, 0,
		200, 0,
	}
	if !bytes.Equal(short, wantShort) {
		t.Fatalf("short fast-path = %x, want %x", short, wantShort)
	}

	var many []inputEvent
	for i := range 20 {
		many = append(many, inputEvent{kind: inputMouse, flags: pointerMove, a: uint16(i), b: uint16(i + 1)})
	}
	long := encodeFastPathInput(many)
	expectedLen := 3 + 1 + 20*7
	if len(long) != expectedLen {
		t.Fatalf("long fast-path len = %d, want %d", len(long), expectedLen)
	}
	if long[0] != 0 || long[1]&fastPathLengthLong == 0 {
		t.Fatalf("long fast-path header = %x", long[:4])
	}
	decodedLen := int(long[1]&^fastPathLengthLong)<<8 | int(long[2])
	if decodedLen != expectedLen || long[3] != 20 {
		t.Fatalf("long fast-path length=%d count=%d, want %d and 20", decodedLen, long[3], expectedLen)
	}
	last := long[len(long)-7:]
	if last[0] != fastPathInputMouse<<fastPathInputCodeShift || binary.LittleEndian.Uint16(last[3:]) != 19 || binary.LittleEndian.Uint16(last[5:]) != 20 {
		t.Fatalf("last event = %x", last)
	}
}

func TestInputQueuePendingHeadCompactionAndPointerZeroing(t *testing.T) {
	done := make(chan struct{})
	var delivered []uint16
	q := newInputQueue(func(events []inputEvent, _ bool) error {
		for _, e := range events {
			delivered = append(delivered, e.a)
		}
		return nil
	}, done, slog.New(slog.DiscardHandler), false)

	// Force queuing via future pacing deadline.
	q.next = time.Now().Add(time.Hour)
	q.pending = make([]inputGroup, 0, 2)
	if err := q.enqueue(
		inputGroup{events: []inputEvent{{kind: inputScancode, a: 1}}},
		inputGroup{events: []inputEvent{{kind: inputScancode, a: 2}}},
	); err != nil {
		t.Fatal(err)
	}
	head := q.popPending()
	if head.events[0].a != 1 {
		t.Fatalf("first popped = %d, want 1", head.events[0].a)
	}
	if q.pendingHead != 1 || q.pending[0].events != nil {
		t.Fatalf("expected pendingHead=1 and zeroed slot 0, got head=%d events=%v", q.pendingHead, q.pending[0].events)
	}
	// Enqueueing at cap must compact in-place without reallocating.
	if err := q.enqueue(inputGroup{events: []inputEvent{{kind: inputScancode, a: 3}}}); err != nil {
		t.Fatal(err)
	}
	if q.pendingHead != 0 || len(q.pending) != 2 || cap(q.pending) != 2 || q.pending[0].events[0].a != 2 || q.pending[1].events[0].a != 3 {
		t.Fatalf("compacted pending = (head=%d, len=%d, cap=%d), want (0, 2, 2)", q.pendingHead, len(q.pending), cap(q.pending))
	}
	close(done)
	_ = delivered
}
