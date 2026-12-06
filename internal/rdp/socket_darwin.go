package rdp

import "golang.org/x/sys/unix"

// NET_SERVICE_TYPE_VI (Interactive Video) from XNU <sys/socket.h>.
// Maps to WMM AC_VI on Wi-Fi so interactive input and graphics traffic
// preempt background bulk downloads.
const netServiceTypeVI = 3

func configureTCPSocket(fd uintptr) {
	_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, netServiceTypeVI)
}
