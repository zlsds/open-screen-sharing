//go:build darwin

package main

import (
	"errors"
	"net/netip"
	"testing"

	"golang.org/x/sys/unix"
)

func TestDiscoverHostAddrs(t *testing.T) {
	addrs, err := discoverHostAddrs("")
	if err != nil {
		t.Fatalf("discoverHostAddrs: %v", err)
	}
	if !addrs.lanIPv4.IsValid() || !addrs.lanIPv4.Is4() {
		t.Fatalf("invalid lanIPv4: %v", addrs.lanIPv4)
	}
	if fakeIPv4Prefix.Contains(addrs.lanIPv4) {
		t.Fatalf("lanIPv4 %s must not be FakeIP 198.18.0.0/15", addrs.lanIPv4)
	}
}

func TestDarwinUDPSamePortDistinctIPsAndWildcard(t *testing.T) {
	addrs, err := discoverHostAddrs("")
	if err != nil {
		t.Skipf("no active LAN IPv4: %v", err)
	}
	v4Any := netip.MustParseAddr("0.0.0.0")
	v4Lo := netip.MustParseAddr("127.0.0.1")
	v4LAN := addrs.lanIPv4

	// 1. Wildcard 0.0.0.0(none) must block specific IP bind on same port with EADDRINUSE.
	p1, err := allocFreePort()
	if err != nil {
		t.Fatal(err)
	}
	sWild, err := openRawUDPSock(v4Any, p1, optNone, nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer sWild.close()
	_, errSpecific := openRawUDPSock(v4Lo, p1, optNone, nil, 0)
	if !errors.Is(errSpecific, unix.EADDRINUSE) {
		t.Fatalf("expected EADDRINUSE binding %s:%d after 0.0.0.0:%d(none), got %v", v4Lo, p1, p1, errSpecific)
	}

	// 2. Distinct specific IPs (127.0.0.1:P vs lanIP:P) must bind without any reuse flags
	// and exchange connected UDP packets bidirectionally.
	p2, err := allocFreePort()
	if err != nil {
		t.Fatal(err)
	}
	sockA, err := openRawUDPSock(v4Lo, p2, optAppleAgent, nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer sockA.close()
	if err := sockA.connect(netip.AddrPortFrom(v4LAN, p2), ""); err != nil {
		t.Fatalf("sockA connect: %v", err)
	}

	sockB, err := openRawUDPSock(v4LAN, p2, optReuseBoth, nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer sockB.close()
	if err := sockB.connect(netip.AddrPortFrom(v4Lo, p2), ""); err != nil {
		t.Fatalf("sockB connect: %v", err)
	}

	msgAB := []byte("ping-ab")
	if err := sockA.send(msgAB); err != nil {
		t.Fatalf("sockA.send: %v", err)
	}
	gotB, fromB, err := sockB.recvFrom()
	if err != nil || string(gotB) != string(msgAB) {
		t.Fatalf("sockB.recvFrom: got=%q from=%s err=%v", gotB, fromB, err)
	}

	msgBA := []byte("pong-ba")
	if err := sockB.send(msgBA); err != nil {
		t.Fatalf("sockB.send: %v", err)
	}
	gotA, fromA, err := sockA.recvFrom()
	if err != nil || string(gotA) != string(msgBA) {
		t.Fatalf("sockA.recvFrom: got=%q from=%s err=%v", gotA, fromA, err)
	}
}
