//go:build darwin

package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

var fakeIPv4Prefix = netip.MustParsePrefix("198.18.0.0/15")

type hostAddrs struct {
	lanIface   string
	lanIfIndex int
	lanIPv4    netip.Addr
	lanIPv6    netip.Addr
	lanIPv6LL  netip.Addr
	lanIPv6Z   string
	has127002  bool
	loAddrs    []netip.Addr
	allLANv4   []string
}

func main() {
	var (
		port    = flag.Int("port", 5900, "RFB TCP port to probe")
		lanIP   = flag.String("lan-ip", "", "override active LAN IPv4 address")
		skipTCP = flag.Bool("skip-tcp", false, "skip Check 1 (TCP RFB handshake)")
		skipUDP = flag.Bool("skip-udp", false, "skip Check 2 (Darwin UDP same-port matrix)")
		skipBin = flag.Bool("skip-bin", false, "skip Check 3 (screensharingd/ScreensharingAgent read-only binary inspection)")
		timeout = flag.Duration("timeout", 4*time.Second, "per-operation network timeout")
	)
	flag.Parse()

	addrs, err := discoverHostAddrs(*lanIP)
	if err != nil {
		fmt.Fprintf(os.Stderr, "discover interfaces: %v\n", err)
		os.Exit(1)
	}

	printHeader(addrs)

	if !*skipTCP {
		runTCPCheck(*port, *timeout, addrs)
	}
	if !*skipUDP {
		runUDPMatrix(addrs)
	}
	if !*skipBin {
		runBinaryCheck()
	}
}

func printHeader(addrs hostAddrs) {
	fmt.Println("================================================================================")
	fmt.Println("OSS Relay Phase 0 Probe (Same-Host screensharingd / Darwin UDP Feasibility)")
	fmt.Println("================================================================================")
	fmt.Printf("GOOS/GOARCH : %s/%s (%s)\n", runtime.GOOS, runtime.GOARCH, runtime.Version())
	if out, err := runCmd(2*time.Second, "uname", "-a"); err == nil {
		fmt.Printf("uname -a    : %s\n", strings.TrimSpace(out))
	}
	if out, err := runCmd(2*time.Second, "sw_vers"); err == nil {
		fmt.Printf("sw_vers     : %s\n", strings.ReplaceAll(strings.TrimSpace(out), "\n", " | "))
	}
	fmt.Printf("lo0 addrs   : %v (127.0.0.2 present: %v)\n", addrs.loAddrs, addrs.has127002)
	fmt.Printf("Active LAN  : iface=%s (idx=%d) ipv4=%s", addrs.lanIface, addrs.lanIfIndex, addrs.lanIPv4)
	if addrs.lanIPv6.IsValid() {
		fmt.Printf(" ipv6=%s", addrs.lanIPv6)
	}
	if addrs.lanIPv6LL.IsValid() {
		fmt.Printf(" linklocal=%s%%%s", addrs.lanIPv6LL, addrs.lanIPv6Z)
	}
	fmt.Println()
	if len(addrs.allLANv4) > 0 {
		fmt.Printf("All UP IPv4 : %s\n", strings.Join(addrs.allLANv4, ", "))
	}
	for _, key := range []string{"net.inet.udp.maxdgram", "kern.ipc.maxsockbuf", "net.inet.ip.forwarding"} {
		if out, err := runCmd(2*time.Second, "sysctl", "-n", key); err == nil {
			fmt.Printf("sysctl %-24s = %s\n", key, strings.TrimSpace(out))
		}
	}
	fmt.Println()
}

func discoverHostAddrs(overrideLAN string) (hostAddrs, error) {
	var res hostAddrs
	ifaces, err := net.Interfaces()
	if err != nil {
		return res, err
	}

	type cand struct {
		name  string
		index int
		ip    netip.Addr
		score int
	}
	var cands []cand

	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		rawAddrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, raw := range rawAddrs {
			ipNet, ok := raw.(*net.IPNet)
			if !ok {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addr = addr.Unmap()
			if iface.Flags&net.FlagLoopback != 0 {
				res.loAddrs = append(res.loAddrs, addr)
				if addr == netip.MustParseAddr("127.0.0.2") {
					res.has127002 = true
				}
				continue
			}
			if addr.Is4() {
				if addr.IsLoopback() || addr.IsUnspecified() || fakeIPv4Prefix.Contains(addr) {
					continue
				}
				res.allLANv4 = append(res.allLANv4, fmt.Sprintf("%s=%s", iface.Name, addr))
				if addr.IsLinkLocalUnicast() {
					continue
				}
				score := 0
				if iface.Name == "en0" {
					score += 100
				} else if strings.HasPrefix(iface.Name, "en") {
					score += 50
				}
				if addr.IsPrivate() {
					score += 10
				}
				cands = append(cands, cand{name: iface.Name, index: iface.Index, ip: addr, score: score})
			} else if addr.Is6() && iface.Name == "en0" {
				if addr.IsLinkLocalUnicast() {
					if !res.lanIPv6LL.IsValid() {
						res.lanIPv6LL = addr
						res.lanIPv6Z = iface.Name
					}
				} else if !res.lanIPv6.IsValid() {
					res.lanIPv6 = addr
				}
			}
		}
	}

	if overrideLAN != "" {
		parsed, err := netip.ParseAddr(strings.TrimSpace(overrideLAN))
		if err != nil || !parsed.Is4() {
			return res, fmt.Errorf("invalid -lan-ip %q", overrideLAN)
		}
		res.lanIPv4 = parsed
		for _, c := range cands {
			if c.ip == parsed {
				res.lanIface = c.name
				res.lanIfIndex = c.index
				break
			}
		}
		if res.lanIface == "" {
			res.lanIface = "override"
		}
		return res, nil
	}

	sort.SliceStable(cands, func(i, j int) bool {
		return cands[i].score > cands[j].score
	})
	if len(cands) == 0 {
		return res, errors.New("no active non-loopback non-link-local IPv4 interface found (use -lan-ip to specify)")
	}
	res.lanIface = cands[0].name
	res.lanIfIndex = cands[0].index
	res.lanIPv4 = cands[0].ip
	return res, nil
}

// ============================================================================
// Check 1: TCP RFB Handshake + Live Process / Socket Inspection
// ============================================================================

type tcpProbeSpec struct {
	name      string
	network   string
	remote    string
	localIP   string
	holdProbe bool
}

func runTCPCheck(port int, timeout time.Duration, addrs hostAddrs) {
	fmt.Println("--------------------------------------------------------------------------------")
	fmt.Println("CHECK 1: TCP RFB Handshake & screensharingd Launch / Socket Inspection")
	fmt.Println("--------------------------------------------------------------------------------")

	printScreensharingStatus("PRE-PROBE")

	lanStr := addrs.lanIPv4.String()
	specs := []tcpProbeSpec{
		{name: "loopback-v4 (auto src -> 127.0.0.1)", network: "tcp4", remote: net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), holdProbe: true},
		{name: "loopback-v6 (auto src -> [::1])", network: "tcp6", remote: net.JoinHostPort("::1", strconv.Itoa(port))},
		{name: fmt.Sprintf("lan-v4 (auto src -> %s)", lanStr), network: "tcp4", remote: net.JoinHostPort(lanStr, strconv.Itoa(port))},
		{name: fmt.Sprintf("lan-src-to-loopback (%s -> 127.0.0.1)", lanStr), network: "tcp4", remote: net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), localIP: lanStr},
		{name: fmt.Sprintf("lan-src-to-lan (%s -> %s)", lanStr, lanStr), network: "tcp4", remote: net.JoinHostPort(lanStr, strconv.Itoa(port)), localIP: lanStr},
		{name: fmt.Sprintf("loopback-src-to-lan (127.0.0.1 -> %s)", lanStr), network: "tcp4", remote: net.JoinHostPort(lanStr, strconv.Itoa(port)), localIP: "127.0.0.1"},
	}

	inspectedLive := false
	for i, spec := range specs {
		if i > 0 {
			time.Sleep(350 * time.Millisecond)
		}
		res := probeRFBTCP(spec, timeout, !inspectedLive)
		if res.bannerEOF {
			// Check if macOS 27 triggered a brief cooldown, wait and retry once.
			fmt.Printf("  [note] %s returned immediate EOF before banner; waiting 1.5s and retrying once...\n", spec.name)
			time.Sleep(1500 * time.Millisecond)
			res = probeRFBTCP(spec, timeout, !inspectedLive)
		}
		if res.capturedLive {
			inspectedLive = true
		}
	}

	time.Sleep(350 * time.Millisecond)
	printScreensharingStatus("POST-PROBE")
	fmt.Println()
}

type tcpProbeResult struct {
	bannerEOF    bool
	capturedLive bool
}

func probeRFBTCP(spec tcpProbeSpec, timeout time.Duration, allowLiveInspect bool) tcpProbeResult {
	var out tcpProbeResult
	dialer := net.Dialer{Timeout: timeout}
	if spec.localIP != "" {
		ip := net.ParseIP(spec.localIP)
		dialer.LocalAddr = &net.TCPAddr{IP: ip, Port: 0}
	}

	t0 := time.Now()
	conn, err := dialer.Dial(spec.network, spec.remote)
	connectRTT := time.Since(t0)
	if err != nil {
		fmt.Printf("[FAIL] %-44s | dial=%v | err=%v\n", spec.name, connectRTT.Round(time.Microsecond), err)
		return out
	}
	defer conn.Close()
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}
	_ = conn.SetDeadline(time.Now().Add(timeout))

	var banner [12]byte
	_, err = io.ReadFull(conn, banner[:])
	bannerRTT := time.Since(t0)
	if err != nil {
		if errors.Is(err, io.EOF) {
			out.bannerEOF = true
		}
		fmt.Printf("[FAIL] %-44s | local=%s remote=%s | connect=%v banner_read=%v | err=%v\n",
			spec.name, conn.LocalAddr(), conn.RemoteAddr(),
			connectRTT.Round(time.Microsecond), bannerRTT.Round(time.Microsecond), err)
		return out
	}

	bannerStr := strings.TrimRight(string(banner[:]), "\r\n")
	var maj, min int
	if _, scanErr := fmt.Sscanf(string(banner[:]), "RFB %03d.%03d\n", &maj, &min); scanErr != nil {
		fmt.Printf("[FAIL] %-44s | local=%s remote=%s | non-RFB banner=%q\n",
			spec.name, conn.LocalAddr(), conn.RemoteAddr(), string(banner[:]))
		return out
	}

	clientVer := "RFB 003.008\n"
	if maj == 3 && (min == 889 || min == 888) {
		clientVer = "RFB 003.889\n"
	} else if maj == 3 && min < 7 {
		clientVer = "RFB 003.003\n"
	}

	if _, err = conn.Write([]byte(clientVer)); err != nil {
		fmt.Printf("[FAIL] %-44s | write client version err=%v\n", spec.name, err)
		return out
	}

	secDesc, secErr := readSecurityTypes(conn, maj, min)
	totalRTT := time.Since(t0)
	if secErr != nil {
		fmt.Printf("[WARN] %-44s | local=%s remote=%s | connect=%v banner=%q (%v) | sec_err=%v\n",
			spec.name, conn.LocalAddr(), conn.RemoteAddr(),
			connectRTT.Round(time.Microsecond), bannerStr, bannerRTT.Round(time.Microsecond), secErr)
	} else {
		fmt.Printf("[OK]   %-44s | local=%-22s remote=%-22s | connect=%v banner=%v total=%v | server=%q | security=[%s]\n",
			spec.name, conn.LocalAddr(), conn.RemoteAddr(),
			connectRTT.Round(time.Microsecond), bannerRTT.Round(time.Microsecond), totalRTT.Round(time.Microsecond),
			bannerStr, secDesc)
	}

	if allowLiveInspect && spec.holdProbe {
		time.Sleep(150 * time.Millisecond)
		printScreensharingStatus("WHILE-TCP-5900-OPEN")
		out.capturedLive = true
	}
	return out
}

func readSecurityTypes(r io.Reader, maj, min int) (string, error) {
	if maj == 3 && min < 7 {
		var t uint32
		if err := binary.Read(r, binary.BigEndian, &t); err != nil {
			return "", err
		}
		if t == 0 {
			reason, rErr := readRFBReason(r)
			return fmt.Sprintf("refused: %q (err=%v)", reason, rErr), nil
		}
		return securityTypeName(t), nil
	}
	var count [1]byte
	if _, err := io.ReadFull(r, count[:]); err != nil {
		return "", err
	}
	if count[0] == 0 {
		reason, rErr := readRFBReason(r)
		if rErr != nil {
			return "", fmt.Errorf("count=0, reason read err: %w", rErr)
		}
		return fmt.Sprintf("count=0 refused(%q)", reason), nil
	}
	types := make([]byte, count[0])
	if _, err := io.ReadFull(r, types); err != nil {
		return "", err
	}
	names := make([]string, len(types))
	for i, b := range types {
		names[i] = securityTypeName(uint32(b))
	}
	return strings.Join(names, ", "), nil
}

func readRFBReason(r io.Reader) (string, error) {
	var n uint32
	if err := binary.Read(r, binary.BigEndian, &n); err != nil {
		return "", err
	}
	if n > 65536 {
		n = 65536
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return "", err
	}
	return string(buf), nil
}

func securityTypeName(t uint32) string {
	names := map[uint32]string{
		1:   "none(1)",
		2:   "vnc-password(2)",
		5:   "rsa-aes(5)",
		6:   "rsa-aes-unencrypted(6)",
		19:  "vencrypt(19)",
		30:  "apple-dh(30)",
		31:  "ask-observe(31)",
		32:  "ask-control(32)",
		33:  "apple-rsa-srp(33)",
		34:  "apple-psk(34)",
		35:  "kerberos(35)",
		36:  "apple-srp(36)",
		129: "rsa-aes-256(129)",
		130: "rsa-aes-256-unencrypted(130)",
	}
	if s, ok := names[t]; ok {
		return s
	}
	return fmt.Sprintf("unknown(%d)", t)
}

func printScreensharingStatus(phase string) {
	fmt.Printf("  >>> Snapshot [%s]:\n", phase)
	if out, err := runCmd(2*time.Second, "pgrep", "-fl", "screensharing|Screensharing|avconferenced"); err == nil && strings.TrimSpace(out) != "" {
		for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
			fmt.Printf("      proc: %s\n", line)
		}
	} else {
		fmt.Println("      proc: (no screensharingd/ScreensharingAgent/avconferenced matching pgrep)")
	}

	if out, err := runCmd(2*time.Second, "launchctl", "print", "system/com.apple.screensharing"); err == nil {
		for _, line := range strings.Split(out, "\n") {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, "active count") ||
				strings.HasPrefix(trimmed, "state =") ||
				strings.HasPrefix(trimmed, "pid =") ||
				strings.HasPrefix(trimmed, "runs =") ||
				strings.HasPrefix(trimmed, "last exit code") ||
				strings.HasPrefix(trimmed, "job state") ||
				strings.Contains(trimmed, "vnc-server") ||
				strings.Contains(trimmed, "bytes to read") {
				fmt.Printf("      launchctl: %s\n", trimmed)
			}
		}
	} else {
		fmt.Printf("      launchctl: error: %v\n", err)
	}

	if out, err := runCmd(2*time.Second, "lsof", "-nP", "-iTCP:5900"); err == nil && strings.TrimSpace(out) != "" {
		for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
			fmt.Printf("      lsof(5900): %s\n", line)
		}
	} else {
		fmt.Println("      lsof(5900): (empty without root or listener held only by launchd PID 1)")
	}

	if out, err := runCmd(2*time.Second, "lsof", "-nP", "-iUDP"); err == nil && strings.TrimSpace(out) != "" {
		var matched []string
		for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
			low := strings.ToLower(line)
			if strings.Contains(low, "screen") || strings.Contains(low, "avconf") || strings.Contains(low, "vnc") || strings.Contains(low, "probe") {
				matched = append(matched, line)
			}
		}
		if len(matched) > 0 {
			for _, m := range matched {
				fmt.Printf("      lsof(UDP): %s\n", m)
			}
		} else {
			fmt.Printf("      lsof(UDP): 0 screensharing/avconferenced UDP sockets owned by current user (total user UDP lines: %d)\n",
				len(strings.Split(strings.TrimSpace(out), "\n"))-1)
		}
	}

	if out, err := runCmd(2*time.Second, "netstat", "-an", "-p", "udp"); err == nil {
		trimmed := strings.TrimSpace(out)
		if trimmed == "" {
			fmt.Println("      netstat -an -p udp: (empty output without root/entitlement on Darwin 27.3.0)")
		} else {
			lines := strings.Split(trimmed, "\n")
			fmt.Printf("      netstat -an -p udp (%d lines, first 5):\n", len(lines))
			for i := 0; i < len(lines) && i < 5; i++ {
				fmt.Printf("        %s\n", lines[i])
			}
		}
	} else {
		fmt.Printf("      netstat -an -p udp: %v\n", err)
	}
}

// ============================================================================
// Check 2: macOS Darwin UDP Same-Port / SO_REUSEPORT / Dual-Address Matrix
// ============================================================================

type sockOpts uint8

const (
	optNone sockOpts = 0
	optReuseAddr sockOpts = 1 << iota
	optReusePort
	optReuseShareUID
)

func (o sockOpts) String() string {
	if o == optNone {
		return "none"
	}
	var parts []string
	if o&optReuseAddr != 0 {
		parts = append(parts, "REUSEADDR")
	}
	if o&optReusePort != 0 {
		parts = append(parts, "REUSEPORT")
	}
	if o&optReuseShareUID != 0 {
		parts = append(parts, "REUSESHAREUID")
	}
	return strings.Join(parts, "+")
}

const (
	optReuseBoth  = optReuseAddr | optReusePort
	optAppleAgent = optReuseAddr | optReusePort | optReuseShareUID
)

type rawUDPSock struct {
	fd     int
	family int
	local  netip.AddrPort
}

func openRawUDPSock(bindIP netip.Addr, port uint16, opts sockOpts, v6only *bool, boundIfIndex int) (*rawUDPSock, error) {
	family := unix.AF_INET
	if bindIP.Is6() {
		family = unix.AF_INET6
	}
	fd, err := unix.Socket(family, unix.SOCK_DGRAM, 0)
	if err != nil {
		return nil, fmt.Errorf("socket: %w", errnoWrap(err))
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = unix.Close(fd)
		}
	}()

	if v6only != nil && family == unix.AF_INET6 {
		val := 0
		if *v6only {
			val = 1
		}
		if err := unix.SetsockoptInt(fd, unix.IPPROTO_IPV6, unix.IPV6_V6ONLY, val); err != nil {
			return nil, fmt.Errorf("setsockopt(IPV6_V6ONLY=%d): %w", val, errnoWrap(err))
		}
	}
	if opts&optReuseAddr != 0 {
		if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_REUSEADDR, 1); err != nil {
			return nil, fmt.Errorf("setsockopt(SO_REUSEADDR): %w", errnoWrap(err))
		}
	}
	if opts&optReusePort != 0 {
		if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_REUSEPORT, 1); err != nil {
			return nil, fmt.Errorf("setsockopt(SO_REUSEPORT): %w", errnoWrap(err))
		}
	}
	if opts&optReuseShareUID != 0 {
		if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_REUSESHAREUID, 1); err != nil {
			return nil, fmt.Errorf("setsockopt(SO_REUSESHAREUID): %w", errnoWrap(err))
		}
	}
	if boundIfIndex > 0 {
		if family == unix.AF_INET6 {
			if err := unix.SetsockoptInt(fd, unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, boundIfIndex); err != nil {
				return nil, fmt.Errorf("setsockopt(IPV6_BOUND_IF=%d): %w", boundIfIndex, errnoWrap(err))
			}
		} else {
			if err := unix.SetsockoptInt(fd, unix.IPPROTO_IP, unix.IP_BOUND_IF, boundIfIndex); err != nil {
				return nil, fmt.Errorf("setsockopt(IP_BOUND_IF=%d): %w", boundIfIndex, errnoWrap(err))
			}
		}
	}
	tv := unix.Timeval{Sec: 0, Usec: 80000} // 80ms read timeout
	if err := unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &tv); err != nil {
		return nil, fmt.Errorf("setsockopt(SO_RCVTIMEO): %w", errnoWrap(err))
	}

	sa := addrPortToSockaddr(netip.AddrPortFrom(bindIP, port), "")
	if err := unix.Bind(fd, sa); err != nil {
		return nil, fmt.Errorf("bind(%s:%d): %w", bindIP, port, errnoWrap(err))
	}

	boundSA, err := unix.Getsockname(fd)
	if err != nil {
		return nil, fmt.Errorf("getsockname: %w", errnoWrap(err))
	}
	localAP := sockaddrToAddrPort(boundSA)
	cleanup = false
	return &rawUDPSock{fd: fd, family: family, local: localAP}, nil
}

func (s *rawUDPSock) connect(remote netip.AddrPort, zone string) error {
	sa := addrPortToSockaddr(remote, zone)
	if err := unix.Connect(s.fd, sa); err != nil {
		return fmt.Errorf("connect(%s): %w", remote, errnoWrap(err))
	}
	return nil
}

func (s *rawUDPSock) send(payload []byte) error {
	_, err := unix.Write(s.fd, payload)
	if err != nil {
		return errnoWrap(err)
	}
	return nil
}

func (s *rawUDPSock) sendTo(payload []byte, dst netip.AddrPort, zone string) error {
	sa := addrPortToSockaddr(dst, zone)
	if err := unix.Sendto(s.fd, payload, 0, sa); err != nil {
		return errnoWrap(err)
	}
	return nil
}

func (s *rawUDPSock) recvFrom() ([]byte, netip.AddrPort, error) {
	var buf [2048]byte
	n, from, err := unix.Recvfrom(s.fd, buf[:], 0)
	if err != nil {
		return nil, netip.AddrPort{}, errnoWrap(err)
	}
	return append([]byte(nil), buf[:n]...), sockaddrToAddrPort(from), nil
}

func (s *rawUDPSock) drain() {
	tv := unix.Timeval{Sec: 0, Usec: 1000}
	_ = unix.SetsockoptTimeval(s.fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &tv)
	var buf [2048]byte
	for {
		_, _, err := unix.Recvfrom(s.fd, buf[:], unix.MSG_DONTWAIT)
		if err != nil {
			break
		}
	}
	tv = unix.Timeval{Sec: 0, Usec: 80000}
	_ = unix.SetsockoptTimeval(s.fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &tv)
}

func (s *rawUDPSock) close() {
	if s != nil && s.fd >= 0 {
		_ = unix.Close(s.fd)
		s.fd = -1
	}
}

func errnoWrap(err error) error {
	if errno, ok := err.(syscall.Errno); ok {
		return fmt.Errorf("%w (errno=%d/%s)", errno, int(errno), errnoName(errno))
	}
	return err
}

func errnoName(e syscall.Errno) string {
	switch e {
	case unix.EADDRINUSE:
		return "EADDRINUSE"
	case unix.EADDRNOTAVAIL:
		return "EADDRNOTAVAIL"
	case unix.ECONNREFUSED:
		return "ECONNREFUSED"
	case unix.EINVAL:
		return "EINVAL"
	case unix.EACCES:
		return "EACCES"
	case unix.EAGAIN:
		return "EAGAIN/EWOULDBLOCK"
	case unix.ENETUNREACH:
		return "ENETUNREACH"
	case unix.EHOSTUNREACH:
		return "EHOSTUNREACH"
	case unix.EAFNOSUPPORT:
		return "EAFNOSUPPORT"
	default:
		return fmt.Sprintf("ERRNO_%d", int(e))
	}
}

func addrPortToSockaddr(ap netip.AddrPort, zone string) unix.Sockaddr {
	addr := ap.Addr()
	if addr.Is4() {
		return &unix.SockaddrInet4{
			Port: int(ap.Port()),
			Addr: addr.As4(),
		}
	}
	sa := &unix.SockaddrInet6{
		Port: int(ap.Port()),
		Addr: addr.As16(),
	}
	z := addr.Zone()
	if z == "" {
		z = zone
	}
	if z != "" {
		if iface, err := net.InterfaceByName(z); err == nil {
			sa.ZoneId = uint32(iface.Index)
		}
	}
	return sa
}

func sockaddrToAddrPort(sa unix.Sockaddr) netip.AddrPort {
	switch v := sa.(type) {
	case *unix.SockaddrInet4:
		return netip.AddrPortFrom(netip.AddrFrom4(v.Addr), uint16(v.Port))
	case *unix.SockaddrInet6:
		addr := netip.AddrFrom16(v.Addr)
		return netip.AddrPortFrom(addr, uint16(v.Port))
	default:
		return netip.AddrPort{}
	}
}

func allocFreePort() (uint16, error) {
	for attempt := 0; attempt < 32; attempt++ {
		s4, err := openRawUDPSock(netip.MustParseAddr("0.0.0.0"), 0, optNone, nil, 0)
		if err != nil {
			return 0, err
		}
		p := s4.local.Port()
		// Also verify [::]:p is free.
		v6only := true
		s6, err6 := openRawUDPSock(netip.IPv6Unspecified(), p, optNone, &v6only, 0)
		s4.close()
		if err6 != nil {
			continue
		}
		s6.close()
		return p, nil
	}
	return 0, errors.New("could not allocate free dual-stack UDP port")
}

type bindTestCase struct {
	name       string
	addrA      netip.Addr
	optsA      sockOpts
	v6onlyA    *bool
	addrB      netip.Addr
	optsB      sockOpts
	v6onlyB    *bool
	sendAtoBIP netip.Addr // destination IP when A sends to B
	sendBtoAIP netip.Addr // destination IP when B sends to A
}

func boolPtr(b bool) *bool { return &b }

func runUDPMatrix(addrs hostAddrs) {
	fmt.Println("--------------------------------------------------------------------------------")
	fmt.Println("CHECK 2: macOS Darwin UDP Same-Port / SO_REUSEPORT / Dual-Address Matrix")
	fmt.Println("--------------------------------------------------------------------------------")

	v4Any := netip.MustParseAddr("0.0.0.0")
	v4Lo := netip.MustParseAddr("127.0.0.1")
	v4LAN := addrs.lanIPv4
	v6Any := netip.IPv6Unspecified()
	v6Lo := netip.IPv6Loopback()

	// Check default IPV6_V6ONLY behavior on Darwin raw sockets vs Go net.ListenUDP.
	printDefaultV6Only()

	fmt.Println("\n[Part 2A] Unconnected bind(same port P) + bidirectional sendto/recvfrom matrix:")
	cases := []bindTestCase{
		// Group 1: Wildcard 0.0.0.0 vs specific / wildcard
		{name: "G1.1  0.0.0.0(none) vs 127.0.0.1(none)", addrA: v4Any, optsA: optNone, addrB: v4Lo, optsB: optNone, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.2  0.0.0.0(none) vs lanIP(none)", addrA: v4Any, optsA: optNone, addrB: v4LAN, optsB: optNone, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G1.3  0.0.0.0(none) vs 127.0.0.1(REUSEADDR+PORT)", addrA: v4Any, optsA: optNone, addrB: v4Lo, optsB: optReuseBoth, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.3b 0.0.0.0(none) vs 127.0.0.1(REUSEPORT only)", addrA: v4Any, optsA: optNone, addrB: v4Lo, optsB: optReusePort, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.4  0.0.0.0(REUSEADDR) vs 127.0.0.1(REUSEADDR)", addrA: v4Any, optsA: optReuseAddr, addrB: v4Lo, optsB: optReuseAddr, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.5  0.0.0.0(REUSEPORT) vs 127.0.0.1(REUSEPORT)", addrA: v4Any, optsA: optReusePort, addrB: v4Lo, optsB: optReusePort, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.6  0.0.0.0(REUSEADDR+PORT) vs 127.0.0.1(REUSEADDR+PORT)", addrA: v4Any, optsA: optReuseBoth, addrB: v4Lo, optsB: optReuseBoth, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.7  0.0.0.0(REUSEADDR+PORT) vs lanIP(REUSEADDR+PORT)", addrA: v4Any, optsA: optReuseBoth, addrB: v4LAN, optsB: optReuseBoth, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G1.8  0.0.0.0(apple-agent) vs 127.0.0.1(REUSEADDR+PORT)", addrA: v4Any, optsA: optAppleAgent, addrB: v4Lo, optsB: optReuseBoth, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G1.9  0.0.0.0(apple-agent) vs lanIP(REUSEADDR+PORT)", addrA: v4Any, optsA: optAppleAgent, addrB: v4LAN, optsB: optReuseBoth, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G1.10 0.0.0.0(REUSEADDR+PORT) vs 0.0.0.0(REUSEADDR+PORT)", addrA: v4Any, optsA: optReuseBoth, addrB: v4Any, optsB: optReuseBoth, sendAtoBIP: v4Lo, sendBtoAIP: v4Lo},
		{name: "G1.11 127.0.0.1(none) vs 0.0.0.0(none) [reverse]", addrA: v4Lo, optsA: optNone, addrB: v4Any, optsB: optNone, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G1.12 127.0.0.1(REUSEADDR+PORT) vs 0.0.0.0(REUSEADDR+PORT)", addrA: v4Lo, optsA: optReuseBoth, addrB: v4Any, optsB: optReuseBoth, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},

		// Group 2: Specific IP vs Specific IP
		{name: "G2.1  127.0.0.1(none) vs lanIP(none)", addrA: v4Lo, optsA: optNone, addrB: v4LAN, optsB: optNone, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G2.2  lanIP(none) vs 127.0.0.1(none)", addrA: v4LAN, optsA: optNone, addrB: v4Lo, optsB: optNone, sendAtoBIP: v4Lo, sendBtoAIP: v4LAN},
		{name: "G2.3  127.0.0.1(REUSEADDR+PORT) vs lanIP(REUSEADDR+PORT)", addrA: v4Lo, optsA: optReuseBoth, addrB: v4LAN, optsB: optReuseBoth, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G2.4  127.0.0.1(apple-agent) vs lanIP(REUSEADDR+PORT)", addrA: v4Lo, optsA: optAppleAgent, addrB: v4LAN, optsB: optReuseBoth, sendAtoBIP: v4LAN, sendBtoAIP: v4Lo},
		{name: "G2.5  127.0.0.1(none) vs 127.0.0.1(none)", addrA: v4Lo, optsA: optNone, addrB: v4Lo, optsB: optNone, sendAtoBIP: v4Lo, sendBtoAIP: v4Lo},
		{name: "G2.6  127.0.0.1(REUSEADDR) vs 127.0.0.1(REUSEADDR)", addrA: v4Lo, optsA: optReuseAddr, addrB: v4Lo, optsB: optReuseAddr, sendAtoBIP: v4Lo, sendBtoAIP: v4Lo},
		{name: "G2.7  127.0.0.1(REUSEPORT) vs 127.0.0.1(REUSEPORT)", addrA: v4Lo, optsA: optReusePort, addrB: v4Lo, optsB: optReusePort, sendAtoBIP: v4Lo, sendBtoAIP: v4Lo},
		{name: "G2.8  127.0.0.1(REUSEADDR+PORT) vs 127.0.0.1(REUSEADDR+PORT)", addrA: v4Lo, optsA: optReuseBoth, addrB: v4Lo, optsB: optReuseBoth, sendAtoBIP: v4Lo, sendBtoAIP: v4Lo},
		{name: "G2.9  127.0.0.1(apple-agent) vs 127.0.0.1(REUSEADDR+PORT)", addrA: v4Lo, optsA: optAppleAgent, addrB: v4Lo, optsB: optReuseBoth, sendAtoBIP: v4Lo, sendBtoAIP: v4Lo},
		{name: "G2.10 lanIP(none) vs lanIP(none)", addrA: v4LAN, optsA: optNone, addrB: v4LAN, optsB: optNone, sendAtoBIP: v4LAN, sendBtoAIP: v4LAN},
		{name: "G2.11 lanIP(REUSEADDR+PORT) vs lanIP(REUSEADDR+PORT)", addrA: v4LAN, optsA: optReuseBoth, addrB: v4LAN, optsB: optReuseBoth, sendAtoBIP: v4LAN, sendBtoAIP: v4LAN},

		// Group 3: IPv6 and cross-family
		{name: "G3.1  [::](none,v6only=1) vs [::1](none,v6only=1)", addrA: v6Any, optsA: optNone, v6onlyA: boolPtr(true), addrB: v6Lo, optsB: optNone, v6onlyB: boolPtr(true), sendAtoBIP: v6Lo, sendBtoAIP: v6Lo},
		{name: "G3.2  [::](REUSE,v6only=1) vs [::1](REUSE,v6only=1)", addrA: v6Any, optsA: optReuseBoth, v6onlyA: boolPtr(true), addrB: v6Lo, optsB: optReuseBoth, v6onlyB: boolPtr(true), sendAtoBIP: v6Lo, sendBtoAIP: v6Lo},
		{name: "G3.3  [::1](none,v6only=1) vs [::1](none,v6only=1)", addrA: v6Lo, optsA: optNone, v6onlyA: boolPtr(true), addrB: v6Lo, optsB: optNone, v6onlyB: boolPtr(true), sendAtoBIP: v6Lo, sendBtoAIP: v6Lo},
		{name: "G3.4  [::1](REUSE,v6only=1) vs [::1](REUSE,v6only=1)", addrA: v6Lo, optsA: optReuseBoth, v6onlyA: boolPtr(true), addrB: v6Lo, optsB: optReuseBoth, v6onlyB: boolPtr(true), sendAtoBIP: v6Lo, sendBtoAIP: v6Lo},
		{name: "G3.5  [::](none,v6only=1) vs 127.0.0.1(none)", addrA: v6Any, optsA: optNone, v6onlyA: boolPtr(true), addrB: v4Lo, optsB: optNone},
		{name: "G3.6  [::](none,v6only=0) vs 127.0.0.1(none)", addrA: v6Any, optsA: optNone, v6onlyA: boolPtr(false), addrB: v4Lo, optsB: optNone},
		{name: "G3.7  [::](REUSE,v6only=0) vs 127.0.0.1(REUSE)", addrA: v6Any, optsA: optReuseBoth, v6onlyA: boolPtr(false), addrB: v4Lo, optsB: optReuseBoth},
		{name: "G3.8  [::1](none,v6only=1) vs 127.0.0.1(none)", addrA: v6Lo, optsA: optNone, v6onlyA: boolPtr(true), addrB: v4Lo, optsB: optNone},
		{name: "G3.9  [::1](none,v6only=1) vs lanIP(none)", addrA: v6Lo, optsA: optNone, v6onlyA: boolPtr(true), addrB: v4LAN, optsB: optNone},
	}

	if addrs.lanIPv6.IsValid() {
		cases = append(cases, bindTestCase{
			name: "G3.10 [::1](none,v6only=1) vs en0_v6(none,v6only=1)",
			addrA: v6Lo, optsA: optNone, v6onlyA: boolPtr(true),
			addrB: addrs.lanIPv6, optsB: optNone, v6onlyB: boolPtr(true),
			sendAtoBIP: addrs.lanIPv6, sendBtoAIP: v6Lo,
		})
	}

	for _, tc := range cases {
		runSingleBindCase(tc)
	}

	fmt.Println("\n[Part 2B] Connected UDP (bind + connect) 4-Tuple & Delivery Matrix (simulating ScreensharingAgent + OSS):")
	runConnectedCases(addrs)
	fmt.Println()
}

func printDefaultV6Only() {
	fd, err := unix.Socket(unix.AF_INET6, unix.SOCK_DGRAM, 0)
	if err == nil {
		rawV6Only, gErr := unix.GetsockoptInt(fd, unix.IPPROTO_IPV6, unix.IPV6_V6ONLY)
		_ = unix.Close(fd)
		fmt.Printf("Default raw AF_INET6 SOCK_DGRAM IPV6_V6ONLY = %d (err=%v)\n", rawV6Only, gErr)
	}
	lc := net.ListenConfig{}
	pc, err := lc.ListenPacket(context.Background(), "udp", "[::]:0")
	if err == nil {
		uc := pc.(*net.UDPConn)
		if sc, scErr := uc.SyscallConn(); scErr == nil {
			var goV6Only int
			var gErr error
			_ = sc.Control(func(fd uintptr) {
				goV6Only, gErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_V6ONLY)
			})
			fmt.Printf("Default Go net.ListenPacket(\"udp\", \"[::]:0\") IPV6_V6ONLY = %d (err=%v)\n", goV6Only, gErr)
		}
		_ = pc.Close()
	}
}

func runSingleBindCase(tc bindTestCase) {
	port, err := allocFreePort()
	if err != nil {
		fmt.Printf("[ERR] %-56s | alloc port: %v\n", tc.name, err)
		return
	}
	sockA, errA := openRawUDPSock(tc.addrA, port, tc.optsA, tc.v6onlyA, 0)
	if errA != nil {
		fmt.Printf("[ERR] %-56s | port=%d A bind failed: %v\n", tc.name, port, errA)
		return
	}
	defer sockA.close()

	sockB, errB := openRawUDPSock(tc.addrB, port, tc.optsB, tc.v6onlyB, 0)
	if errB != nil {
		fmt.Printf("[BIND_ERR] %-51s | port=%d | B_bind_err=%v\n", tc.name, port, errB)
		return
	}
	defer sockB.close()

	if !tc.sendAtoBIP.IsValid() || !tc.sendBtoAIP.IsValid() {
		fmt.Printf("[BIND_OK]  %-51s | port=%d | both bound (cross-family; no direct send test)\n", tc.name, port)
		return
	}

	aToB := probeUnconnectedSend("A->B", sockA, sockB, netip.AddrPortFrom(tc.sendAtoBIP, port))
	sockA.drain()
	sockB.drain()
	bToA := probeUnconnectedSend("B->A", sockB, sockA, netip.AddrPortFrom(tc.sendBtoAIP, port))
	fmt.Printf("[BIND_OK]  %-51s | port=%d | A->B:%s | B->A:%s\n", tc.name, port, aToB, bToA)
}

func probeUnconnectedSend(label string, sender, target *rawUDPSock, dst netip.AddrPort) string {
	token := []byte("oss-probe-" + label)
	if err := sender.sendTo(token, dst, ""); err != nil {
		return fmt.Sprintf("send_err(%v)", err)
	}
	// Check BOTH target and sender to detect self-loop / SO_REUSEPORT stealing!
	type recvOutcome struct {
		who  string
		data []byte
		from netip.AddrPort
		err  error
	}
	ch := make(chan recvOutcome, 2)
	go func() {
		d, f, e := target.recvFrom()
		ch <- recvOutcome{who: "peer", data: d, from: f, err: e}
	}()
	go func() {
		d, f, e := sender.recvFrom()
		ch <- recvOutcome{who: "self", data: d, from: f, err: e}
	}()
	var peerGot, selfGot string
	for i := 0; i < 2; i++ {
		r := <-ch
		if r.who == "peer" {
			if r.err == nil && bytes.Equal(r.data, token) {
				peerGot = fmt.Sprintf("OK(from=%s)", r.from)
			} else if r.err == nil {
				peerGot = fmt.Sprintf("OTHER(%q)", string(r.data))
			} else {
				peerGot = "TIMEOUT"
			}
		} else {
			if r.err == nil && bytes.Equal(r.data, token) {
				selfGot = fmt.Sprintf("SELF_LOOP(from=%s)", r.from)
			}
		}
	}
	if peerGot == "TIMEOUT" && selfGot != "" {
		return selfGot
	}
	if selfGot != "" {
		return peerGot + "+" + selfGot
	}
	return peerGot
}

func runConnectedCases(addrs hostAddrs) {
	v4Any := netip.MustParseAddr("0.0.0.0")
	v4Lo := netip.MustParseAddr("127.0.0.1")
	v4LAN := addrs.lanIPv4

	type connSpec struct {
		name        string
		bindA       netip.Addr
		connA       netip.Addr
		optsA       sockOpts
		bindB       netip.Addr
		connB       netip.Addr // invalid => B stays unconnected
		optsB       sockOpts
		bBoundIfIdx int
	}

	specs := []connSpec{
		{
			name: "C1.1  A=127.0.0.1->lanIP(none) vs B=lanIP->127.0.0.1(none)",
			bindA: v4Lo, connA: v4LAN, optsA: optNone,
			bindB: v4LAN, connB: v4Lo, optsB: optNone,
		},
		{
			name: "C1.2  A=127.0.0.1->lanIP(apple-agent) vs B=lanIP->127.0.0.1(REUSE)",
			bindA: v4Lo, connA: v4LAN, optsA: optAppleAgent,
			bindB: v4LAN, connB: v4Lo, optsB: optReuseBoth,
		},
		{
			name: "C2.1  A=127.0.0.1->lanIP(apple-agent) vs B=lanIP[unconn](none)",
			bindA: v4Lo, connA: v4LAN, optsA: optAppleAgent,
			bindB: v4LAN, optsB: optNone,
		},
		{
			name: "C2.2  A=127.0.0.1->lanIP(apple-agent) vs B=lanIP[unconn](REUSE)",
			bindA: v4Lo, connA: v4LAN, optsA: optAppleAgent,
			bindB: v4LAN, optsB: optReuseBoth,
		},
		{
			name: "C3.1  A=127.0.0.1->127.0.0.1(none) vs B=127.0.0.1->127.0.0.1(none)",
			bindA: v4Lo, connA: v4Lo, optsA: optNone,
			bindB: v4Lo, connB: v4Lo, optsB: optNone,
		},
		{
			name: "C3.2  A=127.0.0.1->127.0.0.1(apple-agent) vs B=127.0.0.1->127.0.0.1(REUSE)",
			bindA: v4Lo, connA: v4Lo, optsA: optAppleAgent,
			bindB: v4Lo, connB: v4Lo, optsB: optReuseBoth,
		},
		{
			name: "C3.3  A=127.0.0.1->127.0.0.1(apple-agent) vs B=127.0.0.1[unconn](REUSE)",
			bindA: v4Lo, connA: v4Lo, optsA: optAppleAgent,
			bindB: v4Lo, optsB: optReuseBoth,
		},
		{
			name: "C4.1  A=lanIP->lanIP(apple-agent) vs B=lanIP->lanIP(REUSE)",
			bindA: v4LAN, connA: v4LAN, optsA: optAppleAgent,
			bindB: v4LAN, connB: v4LAN, optsB: optReuseBoth,
		},
		{
			name: "C5.1  A=0.0.0.0->127.0.0.1(apple-agent) vs B=127.0.0.1->127.0.0.1(REUSE)",
			bindA: v4Any, connA: v4Lo, optsA: optAppleAgent,
			bindB: v4Lo, connB: v4Lo, optsB: optReuseBoth,
		},
		{
			name: "C6.1  A=0.0.0.0->lanIP(apple-agent) vs B=lanIP->127.0.0.1(REUSE)",
			bindA: v4Any, connA: v4LAN, optsA: optAppleAgent,
			bindB: v4LAN, connB: v4Lo, optsB: optReuseBoth,
		},
		{
			name: "C7.1  A=127.0.0.1->lanIP(apple-agent) vs B=lanIP[IP_BOUND_IF=en0]->127.0.0.1",
			bindA: v4Lo, connA: v4LAN, optsA: optAppleAgent,
			bindB: v4LAN, connB: v4Lo, optsB: optReuseBoth,
			bBoundIfIdx: addrs.lanIfIndex,
		},
	}

	if addrs.lanIPv6.IsValid() {
		v6Lo := netip.IPv6Loopback()
		specs = append(specs, connSpec{
			name: "C9.1  A=[::1]->en0_v6(apple-agent) vs B=en0_v6->[::1](REUSE)",
			bindA: v6Lo, connA: addrs.lanIPv6, optsA: optAppleAgent,
			bindB: addrs.lanIPv6, connB: v6Lo, optsB: optReuseBoth,
		})
	}

	for _, sp := range specs {
		port, err := allocFreePort()
		if err != nil {
			fmt.Printf("[ERR] %-64s | alloc port: %v\n", sp.name, err)
			continue
		}
		var v6onlyA, v6onlyB *bool
		if sp.bindA.Is6() {
			v6onlyA = boolPtr(true)
		}
		if sp.bindB.Is6() {
			v6onlyB = boolPtr(true)
		}

		sockA, errA := openRawUDPSock(sp.bindA, port, sp.optsA, v6onlyA, 0)
		if errA != nil {
			fmt.Printf("[FAIL] %-63s | port=%d A bind err=%v\n", sp.name, port, errA)
			continue
		}
		if sp.connA.IsValid() {
			if cErr := sockA.connect(netip.AddrPortFrom(sp.connA, port), ""); cErr != nil {
				fmt.Printf("[FAIL] %-63s | port=%d A connect err=%v\n", sp.name, port, cErr)
				sockA.close()
				continue
			}
		}

		sockB, errB := openRawUDPSock(sp.bindB, port, sp.optsB, v6onlyB, sp.bBoundIfIdx)
		if errB != nil {
			fmt.Printf("[FAIL] %-63s | port=%d B bind err=%v\n", sp.name, port, errB)
			sockA.close()
			continue
		}
		if sp.connB.IsValid() {
			if cErr := sockB.connect(netip.AddrPortFrom(sp.connB, port), ""); cErr != nil {
				fmt.Printf("[FAIL] %-63s | port=%d B connect err=%v\n", sp.name, port, cErr)
				sockA.close()
				sockB.close()
				continue
			}
		}

		aToB := probeConnectedSend("A->B", sockA, sockB, netip.AddrPort{}, true)
		sockA.drain()
		sockB.drain()
		var bDst netip.AddrPort
		bConnected := sp.connB.IsValid()
		if !bConnected {
			bDst = netip.AddrPortFrom(sp.bindA, port)
		}
		bToA := probeConnectedSend("B->A", sockB, sockA, bDst, bConnected)
		sockA.close()
		sockB.close()

		fmt.Printf("[CONN] %-63s | port=%d | A->B:%s | B->A:%s\n", sp.name, port, aToB, bToA)
	}

	// C8: Exact Go net.Dialer (OSS dialLeg) test with 1400B RTP-like packets!
	runGoDialLegProbe(v4Lo, v4LAN)
}

func probeConnectedSend(label string, sender, target *rawUDPSock, dst netip.AddrPort, connected bool) string {
	token := []byte("oss-conn-" + label)
	var err error
	if connected {
		err = sender.send(token)
	} else {
		err = sender.sendTo(token, dst, "")
	}
	if err != nil {
		return fmt.Sprintf("send_err(%v)", err)
	}
	type recvOutcome struct {
		who  string
		data []byte
		from netip.AddrPort
		err  error
	}
	ch := make(chan recvOutcome, 2)
	go func() {
		d, f, e := target.recvFrom()
		ch <- recvOutcome{who: "peer", data: d, from: f, err: e}
	}()
	go func() {
		d, f, e := sender.recvFrom()
		ch <- recvOutcome{who: "self", data: d, from: f, err: e}
	}()
	var peerGot, selfGot string
	for i := 0; i < 2; i++ {
		r := <-ch
		if r.who == "peer" {
			if r.err == nil && bytes.Equal(r.data, token) {
				peerGot = fmt.Sprintf("OK(from=%s)", r.from)
			} else if r.err == nil {
				peerGot = fmt.Sprintf("OTHER(%dB)", len(r.data))
			} else {
				peerGot = fmt.Sprintf("TIMEOUT(%v)", r.err)
			}
		} else {
			if r.err == nil && bytes.Equal(r.data, token) {
				selfGot = fmt.Sprintf("SELF_LOOP(from=%s)", r.from)
			}
		}
	}
	if strings.HasPrefix(peerGot, "TIMEOUT") && selfGot != "" {
		return selfGot
	}
	if selfGot != "" {
		return peerGot + "+" + selfGot
	}
	return peerGot
}

func runGoDialLegProbe(loIP, lanIP netip.Addr) {
	port, err := allocFreePort()
	if err != nil {
		fmt.Printf("[ERR] Go net.Dialer dialLeg simulation: alloc port: %v\n", err)
		return
	}
	dialSamePort := func(local, remote netip.Addr, p uint16) (*net.UDPConn, error) {
		d := net.Dialer{
			LocalAddr: net.UDPAddrFromAddrPort(netip.AddrPortFrom(local, p)),
			Control: func(network, address string, raw syscall.RawConn) error {
				var optErr error
				err := raw.Control(func(fd uintptr) {
					optErr = errors.Join(
						unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEADDR, 1),
						unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEPORT, 1),
					)
				})
				return errors.Join(err, optErr)
			},
		}
		c, err := d.DialContext(context.Background(), "udp", netip.AddrPortFrom(remote, p).String())
		if err != nil {
			return nil, err
		}
		return c.(*net.UDPConn), nil
	}

	cA, errA := dialSamePort(loIP, lanIP, port)
	if errA != nil {
		fmt.Printf("[FAIL] C8 Go net.Dialer (OSS dialLeg) A(%s->%s:%d): %v\n", loIP, lanIP, port, errA)
		return
	}
	defer cA.Close()

	cB, errB := dialSamePort(lanIP, loIP, port)
	if errB != nil {
		fmt.Printf("[FAIL] C8 Go net.Dialer (OSS dialLeg) B(%s->%s:%d): %v\n", lanIP, loIP, port, errB)
		return
	}
	defer cB.Close()

	payloadA := bytes.Repeat([]byte{0xAA}, 1400)
	payloadB := bytes.Repeat([]byte{0xBB}, 1400)
	_ = cA.SetDeadline(time.Now().Add(300 * time.Millisecond))
	_ = cB.SetDeadline(time.Now().Add(300 * time.Millisecond))

	if _, err := cA.Write(payloadA); err != nil {
		fmt.Printf("[FAIL] C8 Go dialLeg A.Write: %v\n", err)
		return
	}
	var buf [2048]byte
	nB, err := cB.Read(buf[:])
	if err != nil || !bytes.Equal(buf[:nB], payloadA) {
		fmt.Printf("[FAIL] C8 Go dialLeg B.Read: n=%d err=%v\n", nB, err)
		return
	}
	if _, err := cB.Write(payloadB); err != nil {
		fmt.Printf("[FAIL] C8 Go dialLeg B.Write: %v\n", err)
		return
	}
	nA, err := cA.Read(buf[:])
	if err != nil || !bytes.Equal(buf[:nA], payloadB) {
		fmt.Printf("[FAIL] C8 Go dialLeg A.Read: n=%d err=%v\n", nA, err)
		return
	}
	fmt.Printf("[PASS] C8 Go net.Dialer (OSS dialLeg) %s:%d <-> %s:%d 1400B bidirectional RTP-size OK!\n",
		loIP, port, lanIP, port)
}

// ============================================================================
// Check 3: Read-only ScreensharingAgent / screensharingd binary inspection
// ============================================================================

func runBinaryCheck() {
	fmt.Println("--------------------------------------------------------------------------------")
	fmt.Println("CHECK 3: Read-Only ScreensharingAgent / screensharingd Inspection")
	fmt.Println("--------------------------------------------------------------------------------")

	agentBin := "/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
	daemonBin := "/System/Library/CoreServices/RemoteManagement/screensharingd.bundle/Contents/MacOS/screensharingd"

	if out, err := runCmd(4*time.Second, "nm", "-arch", "arm64e", "-u", agentBin); err == nil {
		var syms []string
		for _, line := range strings.Split(out, "\n") {
			t := strings.TrimSpace(line)
			switch t {
			case "_socket", "_setsockopt", "_bind", "_connect", "_kAVCKeySharedSocket":
				syms = append(syms, t)
			}
		}
		fmt.Printf("ScreensharingAgent imported socket/AVC symbols: %v\n", syms)
	} else {
		fmt.Printf("ScreensharingAgent nm check skipped/failed: %v\n", err)
	}

	if out, err := runCmd(4*time.Second, "strings", agentBin); err == nil {
		var hits []string
		for _, line := range strings.Split(out, "\n") {
			if strings.Contains(line, "CreateConnectedUDPSocket") ||
				strings.Contains(line, "sendToRemoteAddress:srcAddress:startingUDPPort:") ||
				strings.Contains(line, "unable to create connected socket") {
				hits = append(hits, line)
			}
		}
		fmt.Printf("ScreensharingAgent key strings (%d matches):\n", len(hits))
		for _, h := range hits {
			fmt.Printf("  - %s\n", h)
		}
	} else {
		fmt.Printf("ScreensharingAgent strings check failed: %v\n", err)
	}

	if out, err := runCmd(5*time.Second, "otool", "-arch", "arm64e", "-tV", agentBin); err == nil {
		// Extract the CreateConnectedUDPSocket setsockopt/bind/connect block cleanly.
		lines := strings.Split(out, "\n")
		var extracted []string
		for _, line := range lines {
			if strings.Contains(line, "symbol stub for: _socket") ||
				strings.Contains(line, "symbol stub for: _setsockopt") ||
				strings.Contains(line, "symbol stub for: _bind") ||
				strings.Contains(line, "symbol stub for: _connect") {
				extracted = append(extracted, strings.TrimSpace(line))
			}
		}
		// Find the CreateConnectedUDPSocket address window (where _socket -> 3x _setsockopt -> _bind -> _connect appears).
		foundWindow := false
		for i := range lines {
			if !strings.Contains(lines[i], "symbol stub for: _socket") {
				continue
			}
			limit := min(len(lines), i+45)
			connectIdx := -1
			for k := i + 1; k < limit; k++ {
				if strings.Contains(lines[k], "symbol stub for: _connect") {
					connectIdx = k
					break
				}
			}
			if connectIdx > 0 {
				foundWindow = true
				fmt.Println("ScreensharingAgent CreateConnectedUDPSocket disassembly snippet:")
				start := max(0, i-4)
				end := min(len(lines), connectIdx+5)
				for j := start; j < end; j++ {
					fmt.Printf("  %s\n", lines[j])
				}
				break
			}
		}
		if !foundWindow && len(extracted) == 0 {
			fmt.Println("ScreensharingAgent otool: no socket/bind/connect stubs matched")
		}
	} else {
		fmt.Printf("ScreensharingAgent otool check skipped/failed: %v\n", err)
	}

	if out, err := runCmd(4*time.Second, "strings", daemonBin); err == nil {
		var hits []string
		seen := make(map[string]bool)
		for _, line := range strings.Split(out, "\n") {
			if strings.Contains(line, "VNC_onlyLocalConnectionsAllowed") ||
				strings.Contains(line, "unable to get sockname for local address") ||
				strings.Contains(line, "sent RFBMediaStreamMessage1Encoding") ||
				strings.Contains(line, "base UDP %d stream count") {
				if !seen[line] {
					seen[line] = true
					hits = append(hits, line)
				}
			}
		}
		fmt.Printf("screensharingd key strings (%d matches):\n", len(hits))
		for _, h := range hits {
			fmt.Printf("  - %s\n", h)
		}
	} else {
		fmt.Printf("screensharingd strings check failed: %v\n", err)
	}
	fmt.Println()
}

func runCmd(timeout time.Duration, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return out.String(), err
}
