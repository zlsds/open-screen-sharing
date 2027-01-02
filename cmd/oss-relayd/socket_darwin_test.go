//go:build darwin

package main

import (
	"io"
	"log"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestListenOuterUDPDualStackDontFragmentDarwin(t *testing.T) {
	conn, err := listenOuterUDP(":0", false)
	if err != nil {
		t.Fatalf("listenOuterUDP(\":0\"): %v", err)
	}
	defer conn.Close()

	raw, err := conn.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var df4, df6 int
	var err4, err6 error
	if err := raw.Control(func(fd uintptr) {
		df4, err4 = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_DONTFRAG)
		df6, err6 = unix.GetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_DONTFRAG)
	}); err != nil {
		t.Fatalf("Control: %v", err)
	}
	if err6 != nil || df6 != 1 {
		t.Fatalf("dual-stack outer UDP IPV6_DONTFRAG = %d (err=%v), want 1", df6, err6)
	}
	// On Darwin dual-stack AF_INET6 sockets, IP_DONTFRAG may either succeed (=1)
	// or return EINVAL/ENOPROTOOPT depending on kernel; verify at minimum explicit v4 below.
	if err4 == nil && df4 != 1 {
		t.Fatalf("dual-stack outer UDP IP_DONTFRAG = %d, want 1", df4)
	}

	conn4, err := listenOuterUDP("127.0.0.1:0", true)
	if err != nil {
		t.Fatalf("listenOuterUDP(\"127.0.0.1:0\"): %v", err)
	}
	defer conn4.Close()
	raw4, err := conn4.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	if err := raw4.Control(func(fd uintptr) {
		df4, err4 = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_DONTFRAG)
	}); err != nil {
		t.Fatalf("Control(v4): %v", err)
	}
	if err4 != nil || df4 != 1 {
		t.Fatalf("IPv4 outer UDP IP_DONTFRAG = %d (err=%v), want 1", df4, err4)
	}
}

func TestDarwinNetworkMonitorDebounceAndCleanClose(t *testing.T) {
	var calls atomic.Int32
	done := make(chan struct{}, 4)

	mon := startNetworkMonitor(60*time.Millisecond, func() {
		calls.Add(1)
		select {
		case done <- struct{}{}:
		default:
		}
	}, log.New(io.Discard, "", 0))
	if mon == nil {
		t.Fatal("startNetworkMonitor returned nil on darwin")
	}
	dm, ok := mon.(*darwinNetworkMonitor)
	if !ok {
		t.Fatalf("expected *darwinNetworkMonitor, got %T", mon)
	}

	// Burst 5 wake/network events within 20ms -> debounced into a single callback.
	for range 5 {
		dm.notifyPowerEvent()
		time.Sleep(4 * time.Millisecond)
	}

	select {
	case <-done:
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for debounced network/power callback")
	}
	time.Sleep(100 * time.Millisecond)
	if got := calls.Load(); got != 1 {
		t.Fatalf("debounced callback count = %d, want 1", got)
	}

	// Close must return promptly with zero leaked pollLoop goroutine.
	closeStart := time.Now()
	if err := mon.Close(); err != nil {
		t.Fatalf("Close(): %v", err)
	}
	if elapsed := time.Since(closeStart); elapsed > 500*time.Millisecond {
		t.Fatalf("networkMonitor.Close() took %v, expected prompt shutdown", elapsed)
	}
	// Idempotent second Close.
	if err := mon.Close(); err != nil {
		t.Fatalf("second Close(): %v", err)
	}
}
