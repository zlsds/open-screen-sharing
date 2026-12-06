package rdp

import (
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

func TestConfigureTCPSocketDarwin(t *testing.T) {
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
		t.Fatalf("SO_NET_SERVICE_TYPE = %d, want %d (NET_SERVICE_TYPE_VI)", got, netServiceTypeVI)
	}
}
