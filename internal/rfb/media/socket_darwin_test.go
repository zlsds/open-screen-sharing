package media

import (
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
