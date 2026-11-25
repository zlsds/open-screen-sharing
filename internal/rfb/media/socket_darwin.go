package media

import "golang.org/x/sys/unix"

// NET_SERVICE_TYPE_VI (Interactive Video) from XNU <sys/socket.h>.
const netServiceTypeVI = 3

func configureMediaSocket(fd uintptr) {
	_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, netServiceTypeVI)
}
