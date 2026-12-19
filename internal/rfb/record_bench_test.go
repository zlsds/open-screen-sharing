package rfb

import (
	"slices"
	"testing"
)

func benchmarkRecordMessages() [][]byte {
	messages := make([][]byte, 64)
	for i := range messages {
		messages[i] = benchmarkBytes(4 << 10)
	}
	return messages
}

func encodeRecordBaseline(e *recordEncoder, wire []byte, messages [][]byte) []byte {
	total := 0
	for _, message := range messages {
		total += len(message)
	}
	e.data = slices.Grow(e.data[:0], total)
	for _, message := range messages {
		e.data = append(e.data, message...)
	}
	for data := e.data; len(data) > 0; {
		chunk := min(len(data), recordMaximumBody)
		wire = e.seal(wire, data[:chunk])
		data = data[chunk:]
	}
	return wire
}

func BenchmarkRecordEncoderMultiMessage(b *testing.B) {
	keys := recordKeys{key: [16]byte{1}, iv: [16]byte{2}}
	messages := benchmarkRecordMessages()
	b.Run("BaselineConcat", func(b *testing.B) {
		var e recordEncoder
		_ = e.rekey(keys)
		wire := make([]byte, 0, len(messages)*4096+1024)
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			wire = encodeRecordBaseline(&e, wire[:0], messages)
		}
	})
	b.Run("StreamChunks", func(b *testing.B) {
		var e recordEncoder
		_ = e.rekey(keys)
		wire := make([]byte, 0, len(messages)*4096+1024)
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			wire = e.encode(wire[:0], messages)
		}
	})
}
