package zgfx

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestDecompressMultipartUncompressedSegments(t *testing.T) {
	d := NewDecompressor()
	seg1 := bytes.Repeat([]byte("ABCD"), 1024)
	seg2 := bytes.Repeat([]byte("EFGH"), 512)
	want := append(append([]byte(nil), seg1...), seg2...)

	var wire []byte
	wire = append(wire, descriptorMultipart)
	wire = binary.LittleEndian.AppendUint16(wire, 2)
	wire = binary.LittleEndian.AppendUint32(wire, uint32(len(want)))
	for _, seg := range [][]byte{seg1, seg2} {
		wire = binary.LittleEndian.AppendUint32(wire, uint32(1+len(seg)))
		wire = append(wire, compressionTypeRDP8) // uncompressed
		wire = append(wire, seg...)
	}

	got, err := d.Decompress(wire)
	if err != nil {
		t.Fatalf("Decompress multipart failed: %v", err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("Decompress output mismatch: got %d bytes, want %d", len(got), len(want))
	}
}
