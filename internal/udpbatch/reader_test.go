package udpbatch

import (
	"bytes"
	"errors"
	"math"
	"net"
	"os"
	"testing"
	"time"
)

func TestConnectedBatchReadAndDeadline(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	reader, ok := New(client, 65536, 64)
	if !ok {
		t.Skip("connected UDP batch reader is unavailable")
	}
	defer reader.Release()

	local := client.LocalAddr().(*net.UDPAddr).AddrPort()
	jumbo := bytes.Repeat([]byte{0xab}, 8192)
	packets := [][]byte{{0x1}, jumbo, {}, {0x2}}
	for _, packet := range packets {
		if _, err := server.WriteToUDPAddrPort(packet, local); err != nil {
			t.Fatal(err)
		}
	}
	if err := client.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	for received := 0; received < len(packets); {
		batch, err := reader.Read()
		if err != nil {
			t.Fatal(err)
		}
		for _, packet := range batch {
			if received >= len(packets) || !bytes.Equal(packet, packets[received]) {
				t.Fatalf("unexpected packet %d with %d bytes", received, len(packet))
			}
			received++
		}
		reader.Release()
	}
	if err := client.SetReadDeadline(time.Now().Add(10 * time.Millisecond)); err != nil {
		t.Fatal(err)
	}
	if _, err := reader.Read(); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("expected an idle read timeout, got %v", err)
	}
	if err := client.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := server.WriteToUDPAddrPort(jumbo, local); err != nil {
		t.Fatal(err)
	}
	batch, err := reader.Read()
	if err != nil || len(batch) != 1 || !bytes.Equal(batch[0], jumbo) {
		t.Fatalf("read after deadline returned %d packets and %v", len(batch), err)
	}
}

func TestConnectedBatchDropsTruncatedDatagramCleanly(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	reader, ok := New(client, 4096, 128)
	if !ok {
		t.Skip("connected UDP batch reader is unavailable")
	}
	defer reader.Release()

	local := client.LocalAddr().(*net.UDPAddr).AddrPort()
	exact := bytes.Repeat([]byte{0x11}, 4096)
	overByOne := bytes.Repeat([]byte{0xdd}, 4097)
	oversized := bytes.Repeat([]byte{0xee}, 8192)
	last := bytes.Repeat([]byte{0x22}, 1400)
	for _, packet := range [][]byte{exact, overByOne, oversized, last} {
		if _, err := server.WriteToUDPAddrPort(packet, local); err != nil {
			t.Fatal(err)
		}
	}
	if err := client.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	var got [][]byte
	for len(got) < 2 {
		batch, err := reader.Read()
		if err != nil {
			t.Fatal(err)
		}
		for _, packet := range batch {
			got = append(got, bytes.Clone(packet))
		}
		reader.Release()
	}
	if !bytes.Equal(got[0], exact) || !bytes.Equal(got[1], last) {
		t.Fatalf("unexpected packets after MSG_TRUNC skip: lens=(%d, %d), want (%d, %d)", len(got[0]), len(got[1]), len(exact), len(last))
	}
	if dropped := reader.DroppedOversized(); dropped != 2 {
		t.Fatalf("DroppedOversized() = %d, want 2", dropped)
	}
}

func TestNewRejectsInvalidAndOverflowSizes(t *testing.T) {
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	for _, tc := range [][2]int{
		{0, 1},
		{-1, 1},
		{1, 0},
		{1, -1},
		{math.MaxInt, 1},
		{math.MaxInt - 32, 1},
		{4096, math.MaxInt},
		{1 << 30, 1 << 35},
	} {
		if r, ok := New(client, tc[0], tc[1]); ok || r != nil {
			t.Fatalf("New(packetSize=%d, batchSize=%d) = (%v, %v), want (nil, false)", tc[0], tc[1], r, ok)
		}
	}
}
