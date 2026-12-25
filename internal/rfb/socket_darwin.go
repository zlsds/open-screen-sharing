package rfb

import "golang.org/x/sys/unix"

// NET_SERVICE_TYPE_VI (Interactive Video) from XNU <sys/socket.h>.
// Maps to WMM AC_VI on Wi-Fi so interactive mouse/keyboard input and cursor
// updates preempt background bulk traffic instead of risking AC_BK downgrade.
const netServiceTypeVI = 3

// Keep kernel unsent TCP send queue bounded to 16 KiB so concurrent bulk
// uploads (file transfers, large clipboards) cannot build multi-MB send
// bufferbloat ahead of interactive pointer and keyboard frames.
const tcpNotSentLowat = 16 << 10

// Drop stalled TCP retransmissions after 8 seconds on Darwin instead of
// waiting through the default ~60s+ backoff on silent Wi-Fi/roam blackholes.
const tcpRxtConnDropTimeSeconds = 8

func configureTCPSocket(fd uintptr) {
	_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, netServiceTypeVI)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_NOTSENT_LOWAT, tcpNotSentLowat)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_RXT_CONNDROPTIME, tcpRxtConnDropTimeSeconds)
}
