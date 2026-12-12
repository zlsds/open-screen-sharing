//go:build !darwin

package udpbatch

import (
	"math"
	"net"
	"sync/atomic"

	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
)

type singReader struct {
	waiter           N.ConnectedPacketBatchReadWaiter
	maxPacketSize    int
	buffers          []*buf.Buffer
	packets          [][]byte
	droppedOversized atomic.Uint64
}

func New(conn *net.UDPConn, packetSize, batchSize int) (Reader, bool) {
	if packetSize <= 0 || batchSize <= 0 || packetSize > math.MaxInt-1 {
		return nil, false
	}
	waiter, ok := bufio.CreateConnectedPacketBatchReadWaiter(bufio.NewUnbindPacketConn(conn))
	if !ok {
		return nil, false
	}
	waiter.InitializeReadWaiter(N.ReadWaitOptions{MTU: packetSize + 1, BatchSize: batchSize})
	return &singReader{
		waiter:        waiter,
		maxPacketSize: packetSize,
		packets:       make([][]byte, 0, batchSize),
	}, true
}

func (r *singReader) Read() ([][]byte, error) {
	r.Release()
	buffers, _, err := r.waiter.WaitReadConnectedPackets()
	r.buffers = buffers
	for _, buffer := range buffers {
		if buffer.Len() > r.maxPacketSize {
			r.droppedOversized.Add(1)
			continue
		}
		r.packets = append(r.packets, buffer.Bytes())
	}
	return r.packets, err
}

func (r *singReader) Release() {
	buf.ReleaseMulti(r.buffers)
	r.buffers = nil
	clear(r.packets)
	r.packets = r.packets[:0]
}

func (r *singReader) DroppedOversized() uint64 {
	return r.droppedOversized.Load()
}
