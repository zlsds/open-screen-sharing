package media

import (
	"context"
	"net"
	"net/netip"
	"strings"
	"syscall"

	"github.com/sagernet/sing/common/control"
	E "github.com/sagernet/sing/common/exceptions"
)

// ScreensharingAgent writes the same UDP port into both endpoint sockaddrs
// of each media socket before it binds and connects the socket
// (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434, UUID
// DA1CD9BA-97A1-3758-B425-00FA34B428A3,
// -[SSUDPSender sendToRemoteAddress:srcAddress:startingUDPPort:audioEncryptionKeyViewerToServer:audioEncryptionKeyServerToViewer:video1EncryptionKeyViewerToServer:video1EncryptionKeyServerToViewer:video2EncryptionKeyViewerToServer:video2EncryptionKeyServerToViewer:sessionID:supports60FPS:sendCursor:avcClientName:]
// 0x100008f50..0x100008f58, 0x1000092c8..0x1000092d8, 0x100009534..0x100009544,
// sub_100009aa8 0x100009b2c..0x100009b4c; ScreensharingAgent 766.8,
// macOS 27.2 26B5101f, UUID D8791A89-6EDB-3A0A-A720-EC3F5FB1AD4F,
// -[SSUDPSender sendToRemoteAddress:srcAddress:startingUDPPort:audioEncryptionKeyViewerToServer:audioEncryptionKeyServerToViewer:video1EncryptionKeyViewerToServer:video1EncryptionKeyServerToViewer:video2EncryptionKeyViewerToServer:video2EncryptionKeyServerToViewer:sessionID:supports60FPS:sendCursor:avcClientName:]
// 0x100008f50..0x100008f58, 0x1000092c8..0x1000092d8, 0x100009534..0x100009544,
// sub_100009aa8 0x100009b2c..0x100009b4c).
var (
	fakeIPv4Prefix      = netip.MustParsePrefix("198.18.0.0/15")
	tailscaleIPv4Prefix = netip.MustParsePrefix("100.64.0.0/10")
	tailscaleIPv6Prefix = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
	quad100IPv4Addr     = netip.MustParseAddr("100.100.100.100")
	quad100IPv6Addr     = netip.MustParseAddr("fd7a:115c:a1e0::53")
)

func isFakeIPv4(addr netip.Addr) bool {
	addr = addr.Unmap()
	return addr.Is4() && fakeIPv4Prefix.Contains(addr)
}

type interfaceCandidate struct {
	index int
	name  string
	flags net.Flags
	addrs []netip.Prefix
}

func isExcludedDirectLANInterface(name string) bool {
	lower := strings.ToLower(name)
	for _, prefix := range []string{"pdp_ip", "awdl", "llw", "ap", "anpi"} {
		if strings.HasPrefix(lower, prefix) {
			return true
		}
	}
	return false
}

func isTailscaleInterface(name string, flags net.Flags) bool {
	lower := strings.ToLower(name)
	if strings.HasPrefix(lower, "pdp_ip") {
		return false
	}
	return flags&net.FlagPointToPoint != 0 ||
		strings.HasPrefix(lower, "utun") ||
		strings.HasPrefix(lower, "tailscale")
}

func selectDirectInterface(local, remote netip.Addr, ifaces []interfaceCandidate) (netip.Addr, int, bool) {
	local = local.Unmap()
	remote = remote.Unmap()
	if !isFakeIPv4(local) || !remote.IsValid() || isFakeIPv4(remote) {
		return netip.Addr{}, 0, false
	}

	remoteTS4 := remote.Is4() && tailscaleIPv4Prefix.Contains(remote)
	remoteTS6 := remote.Is6() && tailscaleIPv6Prefix.Contains(remote)

	var (
		bestLANIP    netip.Addr
		bestLANIndex int
		bestLANBits  = -1

		bestTSIP    netip.Addr
		bestTSIndex int
	)

	for _, iface := range ifaces {
		if iface.flags&net.FlagUp == 0 || iface.flags&net.FlagRunning == 0 || iface.flags&net.FlagLoopback != 0 {
			continue
		}
		excludedLAN := isExcludedDirectLANInterface(iface.name)
		tsIface := isTailscaleInterface(iface.name, iface.flags)
		isCellular := strings.HasPrefix(strings.ToLower(iface.name), "pdp_ip")
		for _, prefix := range iface.addrs {
			addr := prefix.Addr().Unmap()
			if !addr.IsValid() || addr.IsLoopback() || addr.IsUnspecified() || isFakeIPv4(addr) {
				continue
			}
			if addr.Is4() != remote.Is4() {
				continue
			}
			normalizedPrefix := netip.PrefixFrom(addr, prefix.Bits())
			if !excludedLAN && normalizedPrefix.IsValid() && normalizedPrefix.Contains(remote) {
				if normalizedPrefix.Bits() > bestLANBits {
					bestLANIP = addr
					bestLANIndex = iface.index
					bestLANBits = normalizedPrefix.Bits()
				}
				continue
			}
			if !bestTSIP.IsValid() {
				if remoteTS4 && tsIface && addr.Is4() && tailscaleIPv4Prefix.Contains(addr) && addr != quad100IPv4Addr {
					bestTSIP = addr
					bestTSIndex = iface.index
				} else if remoteTS6 && !isCellular && addr.Is6() && tailscaleIPv6Prefix.Contains(addr) && addr != quad100IPv6Addr {
					bestTSIP = addr
					bestTSIndex = iface.index
				}
			}
		}
	}

	if bestLANIP.IsValid() {
		return bestLANIP, bestLANIndex, true
	}
	if bestTSIP.IsValid() {
		return bestTSIP, bestTSIndex, true
	}
	return netip.Addr{}, 0, false
}

func findDirectInterface(local, remote netip.Addr) (netip.Addr, int, bool) {
	local = local.Unmap()
	remote = remote.Unmap()
	if !isFakeIPv4(local) || !remote.IsValid() || isFakeIPv4(remote) {
		return netip.Addr{}, 0, false
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return netip.Addr{}, 0, false
	}
	candidates := make([]interfaceCandidate, 0, len(ifaces))
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagRunning == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		prefixes := make([]netip.Prefix, 0, len(addrs))
		for _, raw := range addrs {
			ipNet, ok := raw.(*net.IPNet)
			if !ok {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addr = addr.Unmap()
			ones, bits := ipNet.Mask.Size()
			if bits == 0 {
				continue
			}
			if addr.Is4() && bits == 128 && ones >= 96 {
				ones -= 96
			}
			prefix := netip.PrefixFrom(addr, ones)
			if prefix.IsValid() {
				prefixes = append(prefixes, prefix)
			}
		}
		candidates = append(candidates, interfaceCandidate{
			index: iface.Index,
			name:  iface.Name,
			flags: iface.Flags,
			addrs: prefixes,
		})
	}
	return selectDirectInterface(local, remote, candidates)
}

func dialLeg(local netip.Addr, remote netip.AddrPort, receiveBuffer int, audio bool) (*net.UDPConn, error) {
	local = local.Unmap()
	remoteAddr := remote.Addr().Unmap()
	remote = netip.AddrPortFrom(remoteAddr, remote.Port())

	bindAddr := local
	boundIfIndex := 0
	if isFakeIPv4(local) && !isFakeIPv4(remoteAddr) {
		if directIP, ifIndex, ok := findDirectInterface(local, remoteAddr); ok {
			bindAddr = directIP
			boundIfIndex = ifIndex
		}
	}

	reuseAddr := control.ReuseAddr()
	dialer := net.Dialer{
		LocalAddr: net.UDPAddrFromAddrPort(netip.AddrPortFrom(bindAddr, remote.Port())),
		Control: func(network string, address string, raw syscall.RawConn) error {
			if err := reuseAddr(network, address, raw); err != nil {
				return err
			}
			var optionErr error
			err := raw.Control(func(fd uintptr) {
				if boundIfIndex > 0 {
					optionErr = bindMediaSocketInterface(fd, boundIfIndex, bindAddr.Is6())
				}
				if optionErr == nil {
					configureMediaSocket(fd, audio)
				}
			})
			return E.Errors(err, optionErr)
		},
	}
	conn, err := dialer.DialContext(context.Background(), "udp", remote.String())
	if err != nil {
		return nil, err
	}
	udpConn := conn.(*net.UDPConn)
	err = reportPortUnreachable(udpConn)
	if err != nil {
		_ = udpConn.Close()
		return nil, err
	}
	setReadBufferBestEffort(udpConn, receiveBuffer)
	return udpConn, nil
}

// listenRelayUDP opens an unconnected UDP socket on an ephemeral local port
// for Plan A ReceiverRelay transport, applying direct interface binding (when
// local is a FakeIP) and Darwin WMM QoS (AC_VI for video, AC_VO for audio).
func listenRelayUDP(local netip.Addr, remote netip.Addr, receiveBuffer int, audio bool) (*net.UDPConn, error) {
	local = local.Unmap()
	remote = remote.Unmap()

	network := "udp4"
	if remote.Is6() {
		network = "udp6"
	}

	var bindAddr netip.Addr
	boundIfIndex := 0
	if local.IsValid() {
		bindAddr = local
		if isFakeIPv4(local) && remote.IsValid() && !isFakeIPv4(remote) {
			if directIP, ifIndex, ok := findDirectInterface(local, remote); ok {
				bindAddr = directIP
				boundIfIndex = ifIndex
			}
		}
		if remote.IsValid() && bindAddr.Is4() != remote.Is4() {
			bindAddr = netip.Addr{}
			boundIfIndex = 0
		}
	}
	if !bindAddr.IsValid() {
		if remote.IsValid() && remote.IsLoopback() {
			if remote.Is6() {
				bindAddr = netip.IPv6Loopback()
			} else {
				bindAddr = netip.AddrFrom4([4]byte{127, 0, 0, 1})
			}
		} else if remote.Is6() {
			bindAddr = netip.IPv6Unspecified()
		} else {
			bindAddr = netip.IPv4Unspecified()
		}
	}

	lc := net.ListenConfig{
		Control: func(network string, address string, raw syscall.RawConn) error {
			var optionErr error
			err := raw.Control(func(fd uintptr) {
				if boundIfIndex > 0 {
					optionErr = bindMediaSocketInterface(fd, boundIfIndex, bindAddr.Is6())
				}
				if optionErr == nil {
					configureMediaSocket(fd, audio)
					setRelayDontFragment(fd)
				}
			})
			return E.Errors(err, optionErr)
		},
	}
	pc, err := lc.ListenPacket(context.Background(), network, netip.AddrPortFrom(bindAddr, 0).String())
	if err != nil {
		return nil, err
	}
	udpConn := pc.(*net.UDPConn)
	setReadBufferBestEffort(udpConn, receiveBuffer)
	_ = udpConn.SetWriteBuffer(2 << 20)
	return udpConn, nil
}

// dialRelayControlTCP dials the Plan A control channel (:5902) using the same
// direct-interface bypass as listenRelayUDP when local is a Surge FakeIP so TCP
// and UDP arrive at oss-relayd from the exact same outbound path.
func dialRelayControlTCP(ctx context.Context, local netip.Addr, remote netip.Addr, addr string) (net.Conn, error) {
	local = local.Unmap()
	remote = remote.Unmap()

	var dialer net.Dialer
	if local.IsValid() && isFakeIPv4(local) && remote.IsValid() && !isFakeIPv4(remote) {
		if directIP, ifIndex, ok := findDirectInterface(local, remote); ok && directIP.Is4() == remote.Is4() {
			dialer.LocalAddr = &net.TCPAddr{IP: directIP.AsSlice()}
			if ifIndex > 0 {
				isV6 := directIP.Is6()
				dialer.Control = func(network string, address string, raw syscall.RawConn) error {
					var optionErr error
					err := raw.Control(func(fd uintptr) {
						optionErr = bindMediaSocketInterface(fd, ifIndex, isV6)
					})
					return E.Errors(err, optionErr)
				}
			}
		}
	}
	return dialer.DialContext(ctx, "tcp", addr)
}

// setReadBufferBestEffort requests target SO_RCVBUF and halves down if the OS
// cap (e.g. kern.ipc.maxsockbuf / net.core.rmem_max) rejects the full size,
// instead of silently falling back to the small default socket buffer.
func setReadBufferBestEffort(conn *net.UDPConn, target int) {
	const minBuffer = 256 << 10
	for size := target; size >= minBuffer; size /= 2 {
		if conn.SetReadBuffer(size) == nil {
			return
		}
	}
	_ = conn.SetReadBuffer(target)
}
