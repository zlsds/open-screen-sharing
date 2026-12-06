package rfb

import (
	"context"
	"net"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

func TestConfigureTCPSocketAndDialOptionsDarwin(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()

	accepted := make(chan net.Conn, 1)
	go func() {
		conn, err := listener.Accept()
		if err == nil {
			accepted <- conn
		}
	}()

	var serviceType int
	var noDelay int
	err = connect(context.Background(), &Options{Address: listener.Addr().String()}, nil, func(h *handshake) error {
		tcpConn, ok := h.conn.(*net.TCPConn)
		if !ok {
			t.Fatalf("conn type = %T, want *net.TCPConn", h.conn)
		}
		raw, err := tcpConn.SyscallConn()
		if err != nil {
			return err
		}
		var optErr error
		if err := raw.Control(func(fd uintptr) {
			serviceType, optErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE)
			if optErr == nil {
				noDelay, optErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_NODELAY)
			}
		}); err != nil {
			return err
		}
		if optErr != nil {
			return optErr
		}
		_ = h.conn.Close()
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if serverConn := <-accepted; serverConn != nil {
		_ = serverConn.Close()
	}
	if serviceType != netServiceTypeVI {
		t.Fatalf("SO_NET_SERVICE_TYPE = %d, want %d (NET_SERVICE_TYPE_VI)", serviceType, netServiceTypeVI)
	}
	if noDelay == 0 {
		t.Fatalf("TCP_NODELAY = %d, want non-zero", noDelay)
	}

	// Also confirm direct configureTCPSocket works on raw socket fd.
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(fd)
	configureTCPSocket(uintptr(fd))
	got, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE)
	if err != nil {
		t.Fatal(err)
	}
	if got != netServiceTypeVI {
		t.Fatalf("direct configureTCPSocket SO_NET_SERVICE_TYPE = %d, want %d", got, netServiceTypeVI)
	}
}
