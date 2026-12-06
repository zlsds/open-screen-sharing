package rfb

import "golang.org/x/sys/unix"

// NET_SERVICE_TYPE_VI (Interactive Video) from XNU <sys/socket.h>.
// Maps to WMM AC_VI on Wi-Fi so interactive mouse/keyboard input and cursor
// updates preempt background bulk traffic instead of risking AC_BK downgrade.
const netServiceTypeVI = 3

func configureTCPSocket(fd uintptr) {
	_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, netServiceTypeVI)
}
