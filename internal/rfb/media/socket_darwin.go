package media

import "golang.org/x/sys/unix"

// Network service types from XNU <sys/socket.h>.
const (
	netServiceTypeVI = 3 // NET_SERVICE_TYPE_VI (Interactive Video -> WMM AC_VI)
	netServiceTypeVO = 4 // NET_SERVICE_TYPE_VO (Interactive Voice -> WMM AC_VO)
)

func configureMediaSocket(fd uintptr, audio bool) {
	serviceType := netServiceTypeVI
	if audio {
		serviceType = netServiceTypeVO
	}
	_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, serviceType)
}
