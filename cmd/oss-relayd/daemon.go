package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

var (
	fakeIPv4Prefix = netip.MustParsePrefix("198.18.0.0/15")
	rfbCopyBufPool = sync.Pool{
		New: func() any {
			return new([32 * 1024]byte)
		},
	}
)

const (
	DefaultRFBListen               = ":5901"
	DefaultRFBUpstream             = "127.0.0.1:5900"
	DefaultControlListen           = ":5902"
	DefaultVideoListen             = ":5903"
	DefaultAudioListen             = ":5904"
	DefaultPostUnbindTopologyDelay = 1500 * time.Millisecond
)

// Config configures the Mac-side Plan A relay daemon (oss-relayd).
type Config struct {
	RFBListen      string
	RFBUpstream    string
	ControlListen  string
	VideoListen    string
	AudioListen    string
	LocalSrcIP     string // Optional override for distinct local IP (default: auto-discover active en0 IPv4)
	LocalDstIP     string // Optional override for ScreensharingAgent UDP IP (default: host of RFBUpstream or 127.0.0.1)
	PSK            []byte
	DefaultMode    relay.RelayMode
	MaxPayloadSize int // Default relay.DefaultTunnelMaxPayloadSize (1360B)
	Logger         *log.Logger
}

// DiscoverLocalSourceIP finds an active non-loopback, non-link-local, non-fake-IP
// IPv4 address (preferring en0, then en*, then private IPv4) using the exact
// zero-sudo discovery strategy proven by cmd/oss-relay-probe.
func DiscoverLocalSourceIP(override string) (netip.Addr, string, error) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return netip.Addr{}, "", fmt.Errorf("list interfaces: %w", err)
	}

	type cand struct {
		name  string
		ip    netip.Addr
		score int
	}
	var cands []cand

	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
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
			if !addr.Is4() || addr.IsLoopback() || addr.IsUnspecified() || addr.IsLinkLocalUnicast() || fakeIPv4Prefix.Contains(addr) {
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
			cands = append(cands, cand{name: iface.Name, ip: addr, score: score})
		}
	}

	if trimmed := strings.TrimSpace(override); trimmed != "" {
		parsed, err := netip.ParseAddr(trimmed)
		if err != nil || !parsed.Is4() {
			return netip.Addr{}, "", fmt.Errorf("invalid --local-src IPv4 address %q", override)
		}
		ifaceName := "override"
		for _, c := range cands {
			if c.ip == parsed {
				ifaceName = c.name
				break
			}
		}
		return parsed, ifaceName, nil
	}

	sort.SliceStable(cands, func(i, j int) bool {
		return cands[i].score > cands[j].score
	})
	if len(cands) == 0 {
		return netip.Addr{}, "", errors.New("no active non-loopback IPv4 interface found (pass --local-src to specify)")
	}
	return cands[0].ip, cands[0].name, nil
}

// GeneratePSKHex creates a cryptographically random 32-byte (256-bit) hex PSK.
func GeneratePSKHex() (string, error) {
	var raw [32]byte
	if _, err := io.ReadFull(rand.Reader, raw[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw[:]), nil
}

// WritePSKFile writes a PSK string to path with strict 0600 permissions.
func WritePSKFile(path, psk string) error {
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	return os.WriteFile(path, []byte(strings.TrimSpace(psk)+"\n"), 0o600)
}

// LoadPSK resolves the relay PSK in precedence order:
// 1) explicit --psk flag, 2) --psk-file path, 3) OSS_RELAY_PSK environment variable.
func LoadPSK(flagPSK, pskFile, envPSK string) ([]byte, string, error) {
	if s := strings.TrimSpace(flagPSK); s != "" {
		return []byte(s), "flag", nil
	}
	if p := strings.TrimSpace(pskFile); p != "" {
		raw, err := os.ReadFile(p)
		if err != nil {
			return nil, "", fmt.Errorf("read psk file %q: %w", p, err)
		}
		s := strings.TrimSpace(string(raw))
		if s == "" {
			return nil, "", fmt.Errorf("psk file %q is empty", p)
		}
		return []byte(s), "file:" + p, nil
	}
	if s := strings.TrimSpace(envPSK); s != "" {
		return []byte(s), "env:OSS_RELAY_PSK", nil
	}
	return nil, "", errors.New("no PSK configured (provide --psk, --psk-file, or OSS_RELAY_PSK; generate one with --gen-key)")
}

type relaySessionBinding struct {
	daemon          *Daemon
	sessionID       uint32
	generation      uint64
	videoRelay      *relay.SenderRelay
	audioRelay      *relay.SenderRelay
	ports           relay.RelayPorts
	topoMu          sync.Mutex
	bindTopology    DisplayTopologySnapshot
	bindTopologySet bool
	closeOnce       sync.Once
}

func (b *relaySessionBinding) setBindTopology(snap DisplayTopologySnapshot) {
	b.topoMu.Lock()
	b.bindTopology = snap
	b.bindTopologySet = true
	b.topoMu.Unlock()
}

func (b *relaySessionBinding) getBindTopology() (DisplayTopologySnapshot, bool) {
	b.topoMu.Lock()
	snap := b.bindTopology
	ok := b.bindTopologySet
	b.topoMu.Unlock()
	return snap, ok
}

func (b *relaySessionBinding) Close() error {
	b.closeOnce.Do(func() {
		if b.videoRelay != nil {
			_ = b.videoRelay.Close()
		}
		if b.audioRelay != nil {
			_ = b.audioRelay.Close()
		}
		b.daemon.clearActiveBinding(b)
		b.daemon.logf("session closed: id=0x%08x gen=%d", b.sessionID, b.generation)
		unbindSnap := b.daemon.takeDisplayTopologySnapshot()
		baseline, hasBaseline := b.getBindTopology()
		var basePtr *DisplayTopologySnapshot
		if hasBaseline {
			basePtr = &baseline
		}
		b.daemon.logf("%s", formatDisplayTopologyLog("unbind", b.sessionID, b.generation, unbindSnap, basePtr))
		b.daemon.schedulePostUnbindTopologyCheck(b.sessionID, b.generation, baseline)
	})
	return nil
}

// Daemon runs the Mac-side Plan A relay:
//   - Transparent TCP RFB proxy (<client> <-> :5901 <-> <en0_ip>:0 -> 127.0.0.1:5900)
//   - Authenticated PSK TCP ControlServer (:5902)
//   - Isolated outer UDP sockets for Video (AC_VI, :5903) and Audio (AC_VO, :5904)
//   - Dynamic local <en0_ip>:P <-> 127.0.0.1:P UDP bindings for ScreensharingAgent legs
type Daemon struct {
	cfg           Config
	logger        *log.Logger
	localSrcMu    sync.RWMutex
	localSrcIP    netip.Addr
	localSrcIface string
	discoverSrcFn func(override string) (netip.Addr, string, error)
	localDstIP    netip.Addr

	rfbListener    net.Listener
	controlServer  *relay.ControlServer
	deviceControl  *DeviceController
	videoOuterConn *net.UDPConn
	audioOuterConn *net.UDPConn
	netMon         networkMonitor

	rfbMu       sync.Mutex
	closed      bool
	closeCh     chan struct{}
	closeCtx    context.Context
	closeCancel context.CancelFunc
	rfbConns    map[net.Conn]struct{}
	wg          sync.WaitGroup

	activeMu      sync.Mutex
	activeBinding *relaySessionBinding

	displaySnapshotFn       func() DisplayTopologySnapshot
	postUnbindTopologyDelay time.Duration

	rfbConnectionsTotal atomic.Uint64
	rfbConnectionsLive  atomic.Int64
}

// NewDaemon initializes and binds all listeners and outer QoS UDP sockets.
func NewDaemon(cfg Config) (*Daemon, error) {
	if len(cfg.PSK) == 0 {
		return nil, errors.New("oss-relayd: empty PSK")
	}
	if cfg.RFBListen == "" {
		cfg.RFBListen = DefaultRFBListen
	}
	if cfg.RFBUpstream == "" {
		cfg.RFBUpstream = DefaultRFBUpstream
	}
	if cfg.ControlListen == "" {
		cfg.ControlListen = DefaultControlListen
	}
	if cfg.VideoListen == "" {
		cfg.VideoListen = DefaultVideoListen
	}
	if cfg.AudioListen == "" {
		cfg.AudioListen = DefaultAudioListen
	}
	if cfg.MaxPayloadSize == 0 {
		cfg.MaxPayloadSize = relay.DefaultTunnelMaxPayloadSize
	}
	if cfg.MaxPayloadSize < relay.MinTunnelMaxPayloadSize || cfg.MaxPayloadSize > relay.MaxPayloadSize {
		return nil, fmt.Errorf("oss-relayd: invalid max payload size %d (must be %d..%d)",
			cfg.MaxPayloadSize, relay.MinTunnelMaxPayloadSize, relay.MaxPayloadSize)
	}
	if cfg.DefaultMode > relay.ModePhase2FECRTX {
		cfg.DefaultMode = relay.ModePhase2FECRTX
	}

	localSrc, srcIface, err := DiscoverLocalSourceIP(cfg.LocalSrcIP)
	if err != nil {
		return nil, fmt.Errorf("discover local source IP: %w", err)
	}

	localDstStr := strings.TrimSpace(cfg.LocalDstIP)
	if localDstStr == "" {
		host, _, herr := net.SplitHostPort(cfg.RFBUpstream)
		if herr == nil && host != "" {
			localDstStr = host
		} else {
			localDstStr = "127.0.0.1"
		}
	}
	localDst, err := netip.ParseAddr(localDstStr)
	if err != nil {
		return nil, fmt.Errorf("invalid local destination IP %q: %w", localDstStr, err)
	}
	localDst = localDst.Unmap()

	logger := cfg.Logger
	if logger == nil {
		logger = log.New(os.Stdout, "[oss-relayd] ", log.LstdFlags)
	}

	rfbLn, err := net.Listen("tcp", cfg.RFBListen)
	if err != nil {
		return nil, fmt.Errorf("listen rfb %s: %w", cfg.RFBListen, err)
	}

	videoConn, err := listenOuterUDP(cfg.VideoListen, false)
	if err != nil {
		_ = rfbLn.Close()
		return nil, fmt.Errorf("listen outer video UDP %s: %w", cfg.VideoListen, err)
	}

	audioConn, err := listenOuterUDP(cfg.AudioListen, true)
	if err != nil {
		_ = videoConn.Close()
		_ = rfbLn.Close()
		return nil, fmt.Errorf("listen outer audio UDP %s: %w", cfg.AudioListen, err)
	}

	closeCtx, closeCancel := context.WithCancel(context.Background())
	d := &Daemon{
		cfg:                     cfg,
		logger:                  logger,
		localSrcIP:              localSrc,
		localSrcIface:           srcIface,
		localDstIP:              localDst,
		rfbListener:             rfbLn,
		deviceControl:           NewDeviceController(logger),
		videoOuterConn:          videoConn,
		audioOuterConn:          audioConn,
		closeCh:                 make(chan struct{}),
		closeCtx:                closeCtx,
		closeCancel:             closeCancel,
		rfbConns:                make(map[net.Conn]struct{}),
		displaySnapshotFn:       snapshotDisplayTopology,
		postUnbindTopologyDelay: DefaultPostUnbindTopologyDelay,
	}

	ctrlSrv, err := relay.NewControlServer(cfg.ControlListen, cfg.PSK, d.handleAnnounce)
	if err != nil {
		closeCancel()
		_ = audioConn.Close()
		_ = videoConn.Close()
		_ = rfbLn.Close()
		return nil, fmt.Errorf("listen control %s: %w", cfg.ControlListen, err)
	}
	ctrlSrv.SetDeviceControlHandler(d.deviceControl.Handle)
	d.controlServer = ctrlSrv
	return d, nil
}

// Start launches the RFB TCP proxy, authenticated ControlServer accept loops,
// and event-driven network/power monitor for proactive local source IP refresh.
func (d *Daemon) Start() {
	d.rfbMu.Lock()
	if !d.closed && d.netMon == nil {
		d.netMon = startNetworkMonitor(200*time.Millisecond, d.refreshLocalSrcIPOnNetworkChange, d.logger)
	}
	d.rfbMu.Unlock()

	d.wg.Add(2)
	go func() {
		defer d.wg.Done()
		d.serveRFB()
	}()
	go func() {
		defer d.wg.Done()
		if err := d.controlServer.Serve(); err != nil {
			d.logf("control server exited: %v", err)
		}
	}()
}

// Close shuts down the RFB proxy, ControlServer (and any active media bindings),
// network/power monitor, and outer Video/Audio UDP sockets cleanly.
func (d *Daemon) Close() error {
	d.rfbMu.Lock()
	if d.closed {
		d.rfbMu.Unlock()
		return nil
	}
	d.closed = true
	close(d.closeCh)
	d.closeCancel()
	netMon := d.netMon
	d.netMon = nil
	conns := make([]net.Conn, 0, len(d.rfbConns))
	for c := range d.rfbConns {
		conns = append(conns, c)
	}
	d.rfbMu.Unlock()

	if netMon != nil {
		_ = netMon.Close()
	}
	_ = d.rfbListener.Close()
	for _, c := range conns {
		_ = c.Close()
	}
	_ = d.controlServer.Close()
	if d.deviceControl != nil {
		_ = d.deviceControl.Close()
	}

	d.wg.Wait()

	_ = d.videoOuterConn.Close()
	_ = d.audioOuterConn.Close()
	return nil
}

func (d *Daemon) RFBAddr() net.Addr       { return d.rfbListener.Addr() }
func (d *Daemon) ControlAddr() net.Addr   { return d.controlServer.Addr() }
func (d *Daemon) VideoAddr() *net.UDPAddr { return d.videoOuterConn.LocalAddr().(*net.UDPAddr) }
func (d *Daemon) AudioAddr() *net.UDPAddr { return d.audioOuterConn.LocalAddr().(*net.UDPAddr) }
func (d *Daemon) LocalSrcIP() netip.Addr  { return d.currentLocalSrcIP() }
func (d *Daemon) LocalSrcIface() string {
	d.localSrcMu.RLock()
	iface := d.localSrcIface
	d.localSrcMu.RUnlock()
	return iface
}
func (d *Daemon) LocalDstIP() netip.Addr { return d.localDstIP }

func (d *Daemon) discoverLocalSrcIP() (netip.Addr, string, error) {
	if d.discoverSrcFn != nil {
		return d.discoverSrcFn("")
	}
	return DiscoverLocalSourceIP("")
}

func (d *Daemon) currentLocalSrcIP() netip.Addr {
	d.localSrcMu.RLock()
	ip := d.localSrcIP
	d.localSrcMu.RUnlock()
	return ip
}

func (d *Daemon) refreshLocalSrcIP(failedIP netip.Addr) (netip.Addr, bool) {
	if strings.TrimSpace(d.cfg.LocalSrcIP) != "" {
		return failedIP, false
	}
	if cur := d.currentLocalSrcIP(); cur.IsValid() && cur != failedIP {
		return cur, true
	}
	newIP, newIface, err := d.discoverLocalSrcIP()
	if err != nil || !newIP.IsValid() {
		if err != nil {
			d.logf("refresh local source IP failed: %v", err)
		}
		return failedIP, false
	}
	d.localSrcMu.Lock()
	oldIP, oldIface := d.localSrcIP, d.localSrcIface
	d.localSrcIP = newIP
	d.localSrcIface = newIface
	d.localSrcMu.Unlock()
	if newIP != oldIP || newIface != oldIface {
		d.logf("refreshed local source IP after EADDRNOTAVAIL: %s (%s) -> %s (%s)", oldIP, oldIface, newIP, newIface)
	}
	return newIP, newIP != failedIP
}

// refreshLocalSrcIPOnNetworkChange proactively refreshes localSrcIP when macOS
// reports a PF_ROUTE interface/route change or system wake event.
func (d *Daemon) refreshLocalSrcIPOnNetworkChange() {
	if strings.TrimSpace(d.cfg.LocalSrcIP) != "" {
		return
	}
	newIP, newIface, err := d.discoverLocalSrcIP()
	if err != nil || !newIP.IsValid() {
		return
	}
	d.localSrcMu.Lock()
	oldIP, oldIface := d.localSrcIP, d.localSrcIface
	changed := newIP != oldIP || newIface != oldIface
	if changed {
		d.localSrcIP = newIP
		d.localSrcIface = newIface
	}
	d.localSrcMu.Unlock()
	if changed {
		d.logf("refreshed local source IP on network/power change: %s (%s) -> %s (%s)", oldIP, oldIface, newIP, newIface)
	}
}

// ActiveSessionStats returns a consistent summary of the active relay session.
func (d *Daemon) ActiveSessionStats() (active bool, sessionID uint32, generation uint64, videoM *relay.SenderMetrics, audioM *relay.SenderMetrics) {
	d.activeMu.Lock()
	b := d.activeBinding
	d.activeMu.Unlock()
	if b == nil {
		return false, 0, 0, nil, nil
	}
	if b.videoRelay != nil {
		vm := b.videoRelay.Metrics()
		videoM = &vm
	}
	if b.audioRelay != nil {
		am := b.audioRelay.Metrics()
		audioM = &am
	}
	return true, b.sessionID, b.generation, videoM, audioM
}

func (d *Daemon) clearActiveBinding(b *relaySessionBinding) {
	d.activeMu.Lock()
	if d.activeBinding == b {
		d.activeBinding = nil
	}
	d.activeMu.Unlock()
}

func (d *Daemon) logf(format string, args ...any) {
	if d.logger != nil {
		d.logger.Printf(format, args...)
	}
}

func (d *Daemon) takeDisplayTopologySnapshot() DisplayTopologySnapshot {
	if d.displaySnapshotFn != nil {
		return d.displaySnapshotFn()
	}
	return snapshotDisplayTopology()
}

func (d *Daemon) schedulePostUnbindTopologyCheck(sessionID uint32, gen uint64, baseline DisplayTopologySnapshot) {
	delay := d.postUnbindTopologyDelay
	if delay <= 0 {
		delay = DefaultPostUnbindTopologyDelay
	}
	d.rfbMu.Lock()
	if d.closed {
		d.rfbMu.Unlock()
		return
	}
	d.wg.Add(1)
	d.rfbMu.Unlock()

	go func() {
		defer d.wg.Done()
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-d.closeCh:
			return
		case <-timer.C:
		}
		postSnap := d.takeDisplayTopologySnapshot()
		d.logf("%s", formatDisplayTopologyLog("unbind_post_1500ms", sessionID, gen, postSnap, &baseline))
	}()
}

// serveRFB transparently relays encrypted RFB TCP bytes without inspecting
// credentials or SRTP keys, dialing 127.0.0.1:5900 from <localSrcIP>:0 so
// screensharingd / ScreensharingAgent binds 127.0.0.1:P -> <localSrcIP>:P.
func (d *Daemon) serveRFB() {
	for {
		clientConn, err := d.rfbListener.Accept()
		if err != nil {
			d.rfbMu.Lock()
			closed := d.closed
			d.rfbMu.Unlock()
			if closed {
				return
			}
			d.logf("rfb accept error: %v", err)
			continue
		}

		d.rfbMu.Lock()
		if d.closed {
			d.rfbMu.Unlock()
			_ = clientConn.Close()
			return
		}
		d.rfbConns[clientConn] = struct{}{}
		d.wg.Add(1)
		d.rfbMu.Unlock()

		d.rfbConnectionsTotal.Add(1)
		d.rfbConnectionsLive.Add(1)

		go func(c net.Conn) {
			defer d.wg.Done()
			defer d.rfbConnectionsLive.Add(-1)
			defer func() {
				d.rfbMu.Lock()
				delete(d.rfbConns, c)
				d.rfbMu.Unlock()
				_ = c.Close()
			}()
			d.proxyRFBConn(c)
		}(clientConn)
	}
}

func (d *Daemon) proxyRFBConn(clientConn net.Conn) {
	if tc, ok := clientConn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
		_ = tc.SetKeepAlive(true)
		_ = tc.SetKeepAlivePeriod(15 * time.Second)
	}

	srcIP := d.currentLocalSrcIP()
	dialFrom := func(ip netip.Addr) (net.Conn, error) {
		dialer := &net.Dialer{
			Timeout:   5 * time.Second,
			LocalAddr: &net.TCPAddr{IP: net.IP(ip.AsSlice()), Port: 0},
		}
		return dialer.DialContext(d.closeCtx, "tcp4", d.cfg.RFBUpstream)
	}
	upstreamConn, err := dialFrom(srcIP)
	if err != nil && errors.Is(err, syscall.EADDRNOTAVAIL) {
		if refreshedIP, ok := d.refreshLocalSrcIP(srcIP); ok {
			srcIP = refreshedIP
			upstreamConn, err = dialFrom(srcIP)
		}
	}
	if err != nil {
		d.logf("rfb dial upstream %s from %s failed: %v", d.cfg.RFBUpstream, srcIP, err)
		return
	}

	d.rfbMu.Lock()
	if d.closed {
		d.rfbMu.Unlock()
		_ = upstreamConn.Close()
		return
	}
	d.rfbConns[upstreamConn] = struct{}{}
	d.rfbMu.Unlock()
	defer func() {
		d.rfbMu.Lock()
		delete(d.rfbConns, upstreamConn)
		d.rfbMu.Unlock()
		_ = upstreamConn.Close()
	}()

	if tc, ok := upstreamConn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
		_ = tc.SetKeepAlive(true)
		_ = tc.SetKeepAlivePeriod(15 * time.Second)
	}

	d.logf("rfb proxy established: client=%s <-> %s -> upstream=%s",
		clientConn.RemoteAddr(), upstreamConn.LocalAddr(), upstreamConn.RemoteAddr())

	var copyWg sync.WaitGroup
	copyWg.Add(2)
	go func() {
		defer copyWg.Done()
		bp := rfbCopyBufPool.Get().(*[32 * 1024]byte)
		_, _ = io.CopyBuffer(upstreamConn, clientConn, bp[:])
		rfbCopyBufPool.Put(bp)
		if tc, ok := upstreamConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		_ = upstreamConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	}()
	go func() {
		defer copyWg.Done()
		bp := rfbCopyBufPool.Get().(*[32 * 1024]byte)
		_, _ = io.CopyBuffer(clientConn, upstreamConn, bp[:])
		rfbCopyBufPool.Put(bp)
		if tc, ok := clientConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		_ = clientConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	}()
	copyWg.Wait()
	d.logf("rfb proxy closed: client=%s", clientConn.RemoteAddr())
}

// handleAnnounce runs inside ControlServer after PSK+AEAD authentication, port-bounds
// validation, monotonic generation fencing, and teardown of any previous binding.
func (d *Daemon) handleAnnounce(req relay.AnnounceRequest, remoteAddr net.Addr) (relay.AnnounceResponse, error) {
	mode := req.Mode
	if mode > relay.ModePhase2FECRTX {
		mode = d.cfg.DefaultMode
	}

	controlPeerIP := extractIPFromAddr(remoteAddr)
	videoRemote := resolvePeerUDPAddr(req.ClientUDPAddr, controlPeerIP)
	audioRemote := resolvePeerUDPAddr(req.ClientAudioUDPAddr, controlPeerIP)

	binding := &relaySessionBinding{
		daemon:     d,
		sessionID:  req.SessionID,
		generation: req.Generation,
		ports:      req.Ports,
	}
	go func() {
		snap := d.takeDisplayTopologySnapshot()
		binding.setBindTopology(snap)
		d.logf("%s", formatDisplayTopologyLog("bind", req.SessionID, req.Generation, snap, nil))
	}()

	cleanupOnErr := func() {
		if binding.videoRelay != nil {
			_ = binding.videoRelay.Close()
		}
		if binding.audioRelay != nil {
			_ = binding.audioRelay.Close()
		}
	}

	sessionMaxPayload := effectiveMaxPayloadForPeer(controlPeerIP, d.cfg.MaxPayloadSize)

	// 1. Wire Video SenderRelay on outer AC_VI socket (:5903) for Video1 & Video2.
	if req.Ports.Video.Enabled || req.Ports.Video2.Enabled {
		vRelay, err := relay.NewSenderRelay(relay.SenderConfig{
			SessionID:              req.SessionID,
			Mode:                   mode,
			Conn:                   d.videoOuterConn,
			KeepConnOpen:           true,
			RemoteAddr:             videoRemote,
			AllowedPeerIP:          controlPeerIP,
			AllowNATPeerIPFallback: videoRemote == nil,
			MaxPayloadSize:         sessionMaxPayload,
			NominalK:               8,
			MaxM:                   4,
		})
		if err != nil {
			return relay.AnnounceResponse{}, fmt.Errorf("init video relay: %w", err)
		}
		binding.videoRelay = vRelay

		if req.Ports.Video.Enabled {
			if err := d.bindAndAttachLocalLeg(vRelay, relay.LegVideo1, req.Ports.Video.Port, false); err != nil {
				cleanupOnErr()
				return relay.AnnounceResponse{}, fmt.Errorf("bind local video1 port %d: %w", req.Ports.Video.Port, err)
			}
		}
		if req.Ports.Video2.Enabled {
			if err := d.bindAndAttachLocalLeg(vRelay, relay.LegVideo2, req.Ports.Video2.Port, false); err != nil {
				cleanupOnErr()
				return relay.AnnounceResponse{}, fmt.Errorf("bind local video2 port %d: %w", req.Ports.Video2.Port, err)
			}
		}
	}

	// 2. Wire Audio SenderRelay on separate outer AC_VO socket (:5904) for LegAudio.
	if req.Ports.Audio.Enabled {
		aRelay, err := relay.NewSenderRelay(relay.SenderConfig{
			SessionID:              req.SessionID,
			Mode:                   mode,
			Conn:                   d.audioOuterConn,
			KeepConnOpen:           true,
			RemoteAddr:             audioRemote,
			AllowedPeerIP:          controlPeerIP,
			AllowNATPeerIPFallback: audioRemote == nil,
			MaxPayloadSize:         sessionMaxPayload,
			NominalK:               8,
			MaxM:                   4,
		})
		if err != nil {
			cleanupOnErr()
			return relay.AnnounceResponse{}, fmt.Errorf("init audio relay: %w", err)
		}
		binding.audioRelay = aRelay

		if err := d.bindAndAttachLocalLeg(aRelay, relay.LegAudio, req.Ports.Audio.Port, true); err != nil {
			cleanupOnErr()
			return relay.AnnounceResponse{}, fmt.Errorf("bind local audio port %d: %w", req.Ports.Audio.Port, err)
		}
	}

	d.activeMu.Lock()
	d.activeBinding = binding
	d.activeMu.Unlock()

	d.logf("session bound: id=0x%08x gen=%d peer=%s mode=%s localSrc=%s localDst=%s video=%d(en=%v) video2=%d(en=%v) audio=%d(en=%v) outerVI=%d outerVO=%d mtuPayload=%d",
		req.SessionID, req.Generation, remoteAddr, mode, d.currentLocalSrcIP(), d.localDstIP,
		req.Ports.Video.Port, req.Ports.Video.Enabled,
		req.Ports.Video2.Port, req.Ports.Video2.Enabled,
		req.Ports.Audio.Port, req.Ports.Audio.Enabled,
		d.VideoAddr().Port, d.AudioAddr().Port, sessionMaxPayload)

	return relay.AnnounceResponse{
		Accepted:          true,
		SessionID:         req.SessionID,
		Generation:        req.Generation,
		RelayUDPPort:      uint16(d.VideoAddr().Port),
		RelayAudioUDPPort: uint16(d.AudioAddr().Port),
		MaxPayloadSize:    sessionMaxPayload,
		Mode:              mode,
		BindingCloser:     binding,
	}, nil
}

// effectiveMaxPayloadForPeer caps Tailscale peers (100.64.0.0/10 and fd7a:115c:a1e0::/48)
// and any peer above the universal safe ceiling (1180B) so outer wire packets stay strictly
// <= 1232B (IPv4) / 1252B (IPv6), fitting under 1280B Tailscale utun / 5G / IPv6 / PPPoE /
// Surge tunnels even when traffic arrives via home-router SNAT (e.g. 192.168.173.1).
func effectiveMaxPayloadForPeer(peerIP net.IP, configured int) int {
	const universalSafePayload = relay.DefaultTunnelMaxPayloadSize // 1180B
	if configured <= 0 {
		return universalSafePayload
	}
	if peerIP != nil && peerIP.IsLoopback() {
		return configured
	}
	if configured > universalSafePayload {
		return universalSafePayload
	}
	return configured
}

func (d *Daemon) bindAndAttachLocalLeg(sr *relay.SenderRelay, legID relay.LegID, port uint16, audio bool) error {
	srcIP := d.currentLocalSrcIP()
	listen := func(ip netip.Addr) (*net.UDPConn, error) {
		localBind := net.JoinHostPort(ip.String(), strconv.Itoa(int(port)))
		return listenLocalLegUDP(localBind, audio)
	}
	legConn, err := listen(srcIP)
	if err != nil && errors.Is(err, syscall.EADDRNOTAVAIL) {
		if refreshedIP, ok := d.refreshLocalSrcIP(srcIP); ok {
			srcIP = refreshedIP
			legConn, err = listen(srcIP)
		}
	}
	if err != nil {
		return err
	}
	targetAddr := &net.UDPAddr{
		IP:   net.IP(d.localDstIP.AsSlice()),
		Port: int(port),
	}
	if err := sr.AttachLocalLegUDP(legID, legConn, targetAddr); err != nil {
		_ = legConn.Close()
		return err
	}
	return nil
}

func extractIPFromAddr(a net.Addr) net.IP {
	if a == nil {
		return nil
	}
	switch v := a.(type) {
	case *net.TCPAddr:
		return v.IP
	case *net.UDPAddr:
		return v.IP
	default:
		host, _, err := net.SplitHostPort(a.String())
		if err != nil {
			return nil
		}
		return net.ParseIP(host)
	}
}

// resolvePeerUDPAddr returns a fixed *net.UDPAddr only when the client's announced
// UDP IP matches the authenticated TCP control peer IP (non-NAT LAN/Tailscale/loopback).
// Behind NAT (or if omitted), it returns nil so SenderRelay safely enforces
// AllowedPeerIP == controlPeerIP and performs one-shot port learning after SessionID verification.
func resolvePeerUDPAddr(raw string, controlPeerIP net.IP) *net.UDPAddr {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	uaddr, err := net.ResolveUDPAddr("udp", raw)
	if err != nil || uaddr == nil || uaddr.Port == 0 {
		return nil
	}
	if len(controlPeerIP) > 0 {
		a1, ok1 := netip.AddrFromSlice(uaddr.IP)
		a2, ok2 := netip.AddrFromSlice(controlPeerIP)
		if !ok1 || !ok2 || a1.Unmap() != a2.Unmap() {
			return nil
		}
	}
	return uaddr
}

// CheckReport captures results from `oss-relayd --check`.
type CheckReport struct {
	LocalSrcIP       netip.Addr
	LocalSrcIface    string
	LocalDstIP       netip.Addr
	RFBUpstream      string
	RFBLocalAddr     string
	RFBBanner        string
	RFBConnectRTT    time.Duration
	RFBBannerRTT     time.Duration
	UDPPairPort      uint16
	UDPBidirectional bool
	QoSVISupported   bool
	QoSVOSupported   bool
}

// RunSelfCheck verifies the Phase 0 zero-sudo path live on this Mac:
//  1. Discovers a distinct local IPv4 source address (e.g. en0 IPv4 != 127.0.0.1).
//  2. Dials rfbUpstream (default 127.0.0.1:5900) from <localSrcIP>:0 and reads the RFB banner.
//  3. Binds a same-port dual-address UDP test pair (127.0.0.1:P <-> <localSrcIP>:P
//     with SO_REUSEADDR+SO_REUSEPORT) and confirms bidirectional packet exchange.
//  4. Checks Darwin SO_NET_SERVICE_TYPE VI/VO QoS socket support.
func RunSelfCheck(ctx context.Context, rfbUpstream, localSrcOverride string) (*CheckReport, error) {
	if rfbUpstream == "" {
		rfbUpstream = DefaultRFBUpstream
	}
	localSrc, iface, err := DiscoverLocalSourceIP(localSrcOverride)
	if err != nil {
		return nil, fmt.Errorf("local source IP discovery failed: %w", err)
	}
	host, _, err := net.SplitHostPort(rfbUpstream)
	if err != nil {
		return nil, fmt.Errorf("invalid rfb upstream %q: %w", rfbUpstream, err)
	}
	dstIP, err := netip.ParseAddr(host)
	if err != nil {
		return nil, fmt.Errorf("invalid rfb upstream IP %q: %w", host, err)
	}
	dstIP = dstIP.Unmap()
	if localSrc == dstIP {
		return nil, fmt.Errorf("local source IP %s must differ from RFB upstream IP %s for same-port UDP isolation", localSrc, dstIP)
	}

	rep := &CheckReport{
		LocalSrcIP:    localSrc,
		LocalSrcIface: iface,
		LocalDstIP:    dstIP,
		RFBUpstream:   rfbUpstream,
	}

	// 1. Live TCP RFB banner check using LocalAddr = <localSrcIP>:0 -> 127.0.0.1:5900.
	dialer := &net.Dialer{
		Timeout:   4 * time.Second,
		LocalAddr: &net.TCPAddr{IP: net.IP(localSrc.AsSlice()), Port: 0},
	}
	t0 := time.Now()
	conn, err := dialer.DialContext(ctx, "tcp4", rfbUpstream)
	if err != nil {
		return rep, fmt.Errorf("dial RFB %s from %s: %w", rfbUpstream, localSrc, err)
	}
	rep.RFBConnectRTT = time.Since(t0)
	rep.RFBLocalAddr = conn.LocalAddr().String()
	defer conn.Close()

	_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
	var banner [12]byte
	if _, err := io.ReadFull(conn, banner[:]); err != nil {
		return rep, fmt.Errorf("read RFB banner from %s: %w", rfbUpstream, err)
	}
	rep.RFBBannerRTT = time.Since(t0)
	rep.RFBBanner = strings.TrimRight(string(banner[:]), "\r\n")
	if !strings.HasPrefix(rep.RFBBanner, "RFB ") {
		return rep, fmt.Errorf("unexpected non-RFB banner %q from %s", rep.RFBBanner, rfbUpstream)
	}

	// 2. Dual-address same-port UDP bidirectional check (<dstIP>:P <-> <localSrc>:P, zero sudo).
	agentSock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IP(dstIP.AsSlice()), Port: 0})
	if err != nil {
		return rep, fmt.Errorf("bind mock agent UDP on %s:0: %w", dstIP, err)
	}
	defer agentSock.Close()
	testPort := uint16(agentSock.LocalAddr().(*net.UDPAddr).Port)
	rep.UDPPairPort = testPort

	relaySock, err := listenLocalLegUDP(net.JoinHostPort(localSrc.String(), strconv.Itoa(int(testPort))), false)
	if err != nil {
		return rep, fmt.Errorf("bind relay leg UDP on %s:%d: %w", localSrc, testPort, err)
	}
	defer relaySock.Close()

	pingMsg := []byte("oss-relayd-check-uplink")
	pongMsg := []byte("oss-relayd-check-downlink")
	agentAddr := &net.UDPAddr{IP: net.IP(dstIP.AsSlice()), Port: int(testPort)}
	relayAddr := &net.UDPAddr{IP: net.IP(localSrc.AsSlice()), Port: int(testPort)}

	_ = agentSock.SetReadDeadline(time.Now().Add(1 * time.Second))
	_ = relaySock.SetReadDeadline(time.Now().Add(1 * time.Second))

	if _, err := relaySock.WriteToUDP(pingMsg, agentAddr); err != nil {
		return rep, fmt.Errorf("UDP relay->agent send failed: %w", err)
	}
	var buf [128]byte
	n, fromAgent, err := agentSock.ReadFromUDP(buf[:])
	if err != nil || !bytes.Equal(buf[:n], pingMsg) {
		return rep, fmt.Errorf("UDP relay->agent recv mismatch: from=%v n=%d err=%v", fromAgent, n, err)
	}
	if _, err := agentSock.WriteToUDP(pongMsg, relayAddr); err != nil {
		return rep, fmt.Errorf("UDP agent->relay send failed: %w", err)
	}
	n, fromRelay, err := relaySock.ReadFromUDP(buf[:])
	if err != nil || !bytes.Equal(buf[:n], pongMsg) {
		return rep, fmt.Errorf("UDP agent->relay recv mismatch: from=%v n=%d err=%v", fromRelay, n, err)
	}
	rep.UDPBidirectional = true

	// 3. Verify Darwin AC_VI and AC_VO QoS socket support.
	rep.QoSVISupported = verifySocketQoS(false) == nil
	rep.QoSVOSupported = verifySocketQoS(true) == nil
	return rep, nil
}
