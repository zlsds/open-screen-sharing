//go:build darwin

package main

import (
	"context"
	"net"
	"syscall"

	"golang.org/x/sys/unix"
)

// Network service types from XNU <sys/socket.h> matching internal/rfb/media/qos_darwin.go.
const (
	netServiceTypeVI = 3 // NET_SERVICE_TYPE_VI -> WMM AC_VI (Video)
	netServiceTypeVO = 4 // NET_SERVICE_TYPE_VO -> WMM AC_VO (Audio)
)

const (
	videoSocketBufBytes = 4 << 20 // 4 MiB
	audioSocketBufBytes = 512 << 10
)

// listenOuterUDP binds an outer relay UDP socket with Darwin WMM QoS isolation
// (AC_VI for video, AC_VO for audio) and DF-bit path-MTU protection.
func listenOuterUDP(listenAddr string, audio bool) (*net.UDPConn, error) {
	lc := net.ListenConfig{
		Control: func(network, address string, c syscall.RawConn) error {
			var sockErr error
			if err := c.Control(func(fd uintptr) {
				if err := unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEADDR, 1); err != nil {
					sockErr = err
					return
				}
				serviceType := netServiceTypeVI
				if audio {
					serviceType = netServiceTypeVO
				}
				_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, serviceType)

				// Prevent silent IP fragmentation on outer Tailscale/Wi-Fi paths.
				// Set both IPv4 and IPv6 DF bits so dual-stack sockets enforce DF on both families.
				setDontFragment(int(fd))
			}); err != nil {
				return err
			}
			return sockErr
		},
	}

	pc, err := lc.ListenPacket(context.Background(), "udp", listenAddr)
	if err != nil {
		return nil, err
	}
	uconn := pc.(*net.UDPConn)
	bufBytes := videoSocketBufBytes
	if audio {
		bufBytes = audioSocketBufBytes
	}
	setSocketBuffersBestEffort(uconn, bufBytes)
	return uconn, nil
}

// listenLocalLegUDP binds a local Mac-side UDP leg socket (<localSrcIP>:P) with
// SO_REUSEADDR + SO_REUSEPORT so it coexists cleanly with ScreensharingAgent's
// 127.0.0.1:P socket without sudo or a 127.0.0.2 loopback alias.
func listenLocalLegUDP(bindAddr string, audio bool) (*net.UDPConn, error) {
	lc := net.ListenConfig{
		Control: func(network, address string, c syscall.RawConn) error {
			var sockErr error
			if err := c.Control(func(fd uintptr) {
				if err := unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEADDR, 1); err != nil {
					sockErr = err
					return
				}
				if err := unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEPORT, 1); err != nil {
					sockErr = err
					return
				}
				serviceType := netServiceTypeVI
				if audio {
					serviceType = netServiceTypeVO
				}
				_ = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, serviceType)
			}); err != nil {
				return err
			}
			return sockErr
		},
	}

	pc, err := lc.ListenPacket(context.Background(), "udp4", bindAddr)
	if err != nil {
		return nil, err
	}
	uconn := pc.(*net.UDPConn)
	bufBytes := videoSocketBufBytes
	if audio {
		bufBytes = audioSocketBufBytes
	}
	setSocketBuffersBestEffort(uconn, bufBytes)
	return uconn, nil
}

func setDontFragment(fd int) {
	_ = unix.SetsockoptInt(fd, unix.IPPROTO_IP, unix.IP_DONTFRAG, 1)
	_ = unix.SetsockoptInt(fd, unix.IPPROTO_IPV6, unix.IPV6_DONTFRAG, 1)
}

func verifySocketQoS(audio bool) error {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM, 0)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	serviceType := netServiceTypeVI
	if audio {
		serviceType = netServiceTypeVO
	}
	return unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_NET_SERVICE_TYPE, serviceType)
}

func setSocketBuffersBestEffort(conn *net.UDPConn, target int) {
	for size := target; size >= 64<<10; size /= 2 {
		if err := conn.SetReadBuffer(size); err == nil {
			break
		}
	}
	for size := target; size >= 64<<10; size /= 2 {
		if err := conn.SetWriteBuffer(size); err == nil {
			break
		}
	}
}
