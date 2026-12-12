package media

import "golang.org/x/sys/unix"

// Network service types from XNU <sys/socket.h>.
const (
	netServiceTypeVI = 3 // NET_SERVICE_TYPE_VI (Interactive Video -> WMM AC_VI)
	netServiceTypeVO = 4 // NET_SERVICE_TYPE_VO (Interactive Voice -> WMM AC_VO)
)

func bindMediaSocketInterface(fd uintptr, ifaceIndex int, isIPv6 bool) error {
	if ifaceIndex <= 0 {
		return nil
	}
	if isIPv6 {
		return unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, ifaceIndex)
	}
	return unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, ifaceIndex)
}

func configureMediaSocket(fd uintptr, audio bool) {
	serviceType := netServiceTypeVI
	if audio {
		serviceType = netServiceTypeVO
	}
	_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, serviceType)
}
