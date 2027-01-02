package media

import (
	"net"
	"net/netip"
	"testing"

	"golang.org/x/sys/unix"
)

func TestDialLegSocketQoSAndBuffersDarwin(t *testing.T) {
	loopback := netip.MustParseAddr("127.0.0.1")

	videoConn, err := dialLeg(loopback, netip.AddrPortFrom(loopback, 49152), videoReceiveBuffer, false)
	if err != nil {
		t.Fatal(err)
	}
	defer videoConn.Close()

	audioConn, err := dialLeg(loopback, netip.AddrPortFrom(loopback, 49154), audioReceiveBuffer, true)
	if err != nil {
		t.Fatal(err)
	}
	defer audioConn.Close()

	inspect := func(name string, wantQoS int, wantMinRcvBuf int, rawErr func(func(uintptr)) error) {
		t.Helper()
		var qos, rcvBuf int
		var optErr error
		if err := rawErr(func(fd uintptr) {
			qos, optErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE)
			if optErr == nil {
				rcvBuf, optErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_RCVBUF)
			}
		}); err != nil {
			t.Fatalf("%s Control: %v", name, err)
		}
		if optErr != nil {
			t.Fatalf("%s getsockopt: %v", name, optErr)
		}
		if qos != wantQoS {
			t.Fatalf("%s SO_NET_SERVICE_TYPE = %d, want %d", name, qos, wantQoS)
		}
		if rcvBuf < wantMinRcvBuf {
			t.Fatalf("%s SO_RCVBUF = %d, want >= %d", name, rcvBuf, wantMinRcvBuf)
		}
	}

	videoRaw, err := videoConn.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	inspect("video", netServiceTypeVI, 4<<20, videoRaw.Control)

	audioRaw, err := audioConn.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	inspect("audio", netServiceTypeVO, audioReceiveBuffer, audioRaw.Control)
}

func TestBindMediaSocketInterfaceDarwin(t *testing.T) {
	lo, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatalf("InterfaceByName(lo0): %v", err)
	}

	conn4, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer conn4.Close()
	raw4, err := conn4.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var setErr, getErr error
	var gotIdx int
	if err := raw4.Control(func(fd uintptr) {
		setErr = bindMediaSocketInterface(fd, lo.Index, false)
		if setErr == nil {
			gotIdx, getErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF)
		}
	}); err != nil {
		t.Fatalf("Control(v4): %v", err)
	}
	if setErr != nil || getErr != nil || gotIdx != lo.Index {
		t.Fatalf("IP_BOUND_IF: setErr=%v getErr=%v got=%d want=%d", setErr, getErr, gotIdx, lo.Index)
	}

	conn6, err := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback})
	if err != nil {
		t.Skipf("IPv6 loopback unavailable: %v", err)
	}
	defer conn6.Close()
	raw6, err := conn6.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	if err := raw6.Control(func(fd uintptr) {
		setErr = bindMediaSocketInterface(fd, lo.Index, true)
		if setErr == nil {
			gotIdx, getErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF)
		}
	}); err != nil {
		t.Fatalf("Control(v6): %v", err)
	}
	if setErr != nil || getErr != nil || gotIdx != lo.Index {
		t.Fatalf("IPV6_BOUND_IF: setErr=%v getErr=%v got=%d want=%d", setErr, getErr, gotIdx, lo.Index)
	}
}

func TestListenRelayUDPDontFragmentDarwin(t *testing.T) {
	v4 := netip.MustParseAddr("127.0.0.1")
	conn4, err := listenRelayUDP(v4, v4, videoReceiveBuffer, false)
	if err != nil {
		t.Fatalf("listenRelayUDP(v4): %v", err)
	}
	defer conn4.Close()

	raw4, err := conn4.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var df4 int
	var optErr error
	if err := raw4.Control(func(fd uintptr) {
		df4, optErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_DONTFRAG)
	}); err != nil {
		t.Fatalf("raw4.Control: %v", err)
	}
	if optErr != nil || df4 != 1 {
		t.Fatalf("listenRelayUDP(v4) IP_DONTFRAG = %d (err=%v), want 1", df4, optErr)
	}

	v6 := netip.IPv6Loopback()
	conn6, err := listenRelayUDP(v6, v6, audioReceiveBuffer, true)
	if err != nil {
		t.Skipf("IPv6 loopback unavailable: %v", err)
	}
	defer conn6.Close()

	raw6, err := conn6.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var df6 int
	if err := raw6.Control(func(fd uintptr) {
		df6, optErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_DONTFRAG)
	}); err != nil {
		t.Fatalf("raw6.Control: %v", err)
	}
	if optErr != nil || df6 != 1 {
		t.Fatalf("listenRelayUDP(v6) IPV6_DONTFRAG = %d (err=%v), want 1", df6, optErr)
	}
}
