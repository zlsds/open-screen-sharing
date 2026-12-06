package rdp

import (
	"bytes"
	"encoding/binary"
	"testing"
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
