//go:build !darwin

package udpbatch

import (
	"net"

	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
)

type singReader struct {
	waiter  N.ConnectedPacketBatchReadWaiter
	buffers []*buf.Buffer
	packets [][]byte
}

func New(conn *net.UDPConn, packetSize, batchSize int) (Reader, bool) {
	waiter, ok := bufio.CreateConnectedPacketBatchReadWaiter(bufio.NewUnbindPacketConn(conn))
	if !ok {
		return nil, false
	}
	waiter.InitializeReadWaiter(N.ReadWaitOptions{MTU: packetSize, BatchSize: batchSize})
	return &singReader{waiter: waiter, packets: make([][]byte, 0, batchSize)}, true
}

func (r *singReader) Read() ([][]byte, error) {
	r.Release()
	buffers, _, err := r.waiter.WaitReadConnectedPackets()
	r.buffers = buffers
	for _, buffer := range buffers {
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
