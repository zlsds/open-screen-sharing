package rdpeudp

import (
	"encoding/binary"
	"io"
	"log/slog"
	"net"
	"testing"
	"time"
)

func BenchmarkReliableUDPReceive(b *testing.B) {
	const count, size = 32, 1200
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		b.Fatal(err)
	}
	defer server.Close()
	socket, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		b.Fatal(err)
	}
	if err := socket.SetReadBuffer(4 << 20); err != nil {
		b.Fatal(err)
	}
	c := &Conn{
		socket: socket, logger: slog.New(slog.DiscardHandler), done: make(chan struct{}),
		version: version1, connected: true, reorder: make(map[uint64][]byte),
		timer:       time.AfterFunc(time.Hour, func() {}),
		keepAliveAt: time.Now().Add(keepAlive), rto: initialRTO,
	}
	c.readable.L = &c.access
	c.connectUDP1(window)
	received := make(chan struct{})
	go func() {
		defer close(received)
		c.receive()
	}()
	defer func() {
		_ = c.Close()
		<-received
	}()

	local := socket.LocalAddr().(*net.UDPAddr).AddrPort()
	var seq uint32 = 1
	packet := make([]byte, headerLength+sourceHeaderLength+size)
	binary.BigEndian.PutUint16(packet[4:], window)
	binary.BigEndian.PutUint16(packet[6:], flagData)
	output := make([]byte, count*size)
	b.SetBytes(count * size)
	for b.Loop() {
		for i := range count {
			index := i ^ 1
			binary.BigEndian.PutUint32(packet[12:], seq+uint32(index))
			packet[16] = byte(index)
			if _, err := server.WriteToUDPAddrPort(packet, local); err != nil {
				b.Fatal(err)
			}
		}
		if _, err := io.ReadFull(c, output); err != nil {
			b.Fatal(err)
		}
		for i := range count {
			if output[i*size] != byte(i) {
				b.Fatalf("packet %d carries %d", i, output[i*size])
			}
		}
		seq += count
	}
}
