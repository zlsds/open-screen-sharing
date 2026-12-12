package outbox

import (
	"context"
	"net"
	"testing"
)

type batchBenchmarkConn struct {
	net.Conn
	writes int
}

func (c *batchBenchmarkConn) Write(p []byte) (int, error) {
	c.writes++
	return len(p), nil
}

func BenchmarkInputOutboxBatch(b *testing.B) {
	const bursts = 16
	conn := &batchBenchmarkConn{}
	writer := NewWriter(conn)
	box := New()
	go func() {
		if err := writer.Run(context.Background(), box); err != nil {
			b.Error(err)
		}
	}()
	defer box.Close(nil)
	motion := []byte{5, 0, 0, 1, 0, 2}
	button := []byte{5, 1, 0, 1, 0, 2}
	key := []byte{4, 1, 0, 0, 0, 0, 0, 'a'}
	for b.Loop() {
		for range bursts {
			for range 4 {
				if err := box.Push(motion, true); err != nil {
					b.Fatal(err)
				}
			}
			if err := box.Push(button, false); err != nil {
				b.Fatal(err)
			}
		}
		if err := box.PushWait(key); err != nil {
			b.Fatal(err)
		}
	}
	b.ReportMetric(float64(conn.writes)/float64(b.N), "writes/op")
}
