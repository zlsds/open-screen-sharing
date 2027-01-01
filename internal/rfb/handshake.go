package rfb

import (
	"cmp"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/nekohasekai/open-screen-sharing/internal/gss"
	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

var ErrAuthenticationFailed = E.New("rfb: authentication failed")

var ErrPermissionDenied = E.New("rfb: the request to share the screen was declined")

type ProtocolVersion struct {
	Major int
	Minor int
}

func (v ProtocolVersion) String() string {
	return fmt.Sprintf("%03d.%03d", v.Major, v.Minor)
}

func (v ProtocolVersion) apple() bool {
	return v.Major == 3 && (v.Minor == 889 || v.Minor == 888)
}

type ServerInfo struct {
	Version       ProtocolVersion
	Dialect       Dialect
	SecurityTypes []SecurityType
	SecurityType  SecurityType
	Name          string
	Width         int
	Height        int
	PixelFormat   PixelFormat
	Flags         uint32
	Commands      [16]byte
	Extended      bool
}

const (
	ServerFlagObserveOnly         uint32 = 0x01
	ServerFlagControlPrivilege    uint32 = 0x02
	ServerFlagSessionSelect       uint32 = 0x04
	ServerFlagCaptureNotPermitted uint32 = 0x08
	ServerFlagExtended            uint32 = 0x10
)

func (s *ServerInfo) Accepts(messageType uint8) bool {
	index := int(messageType) / 8
	if !s.Extended || index >= len(s.Commands) {
		return false
	}
	return s.Commands[index]&(0x80>>(messageType%8)) != 0
}

func (s *ServerInfo) MaximumVirtualDisplays() int {
	return int(s.Flags >> 5)
}

type handshake struct {
	ctx       context.Context
	conn      net.Conn
	stream    *stream
	writer    *outbox.Writer
	options   *Options
	logger    *slog.Logger
	info      ServerInfo
	method    Method
	preferred []Method
	fallback  *securityFallback
	wrapKey   []byte
	kerberos  *gss.Initiator
	selected  func(SecurityType)
}

// screensharingd removes a viewer about 200 ms after a login check closes its connection. On macOS 27
// ScreenSharingLiveActivityAgent then ends its Live Activity, takes that end for a request to disconnect
// every viewer and passes it on; screensharingd closes all connections open at that moment and, if there
// was any, closes new ones without a greeting for 480 ticks of 1/60 s (ScreenSharingLiveActivityAgent,
// macOS 27.3 26C5047e, "Handling disconnect all request from Live Activity" 5 to 12 ms after
// screensharingd's "Remove viewer"; screensharingd 756.36.5.2, macOS 27.0.1 26A434,
// UUID 44908B06-F788-3822-ABC4-2285001F6A8D, sub_100007ab8 0x100007bdc..0x100007bf4,
// sub_10002fcb4 0x10002fd14..0x10002fdb0).
const maxCooldownTargets = 32

var (
	loginCheckRemoval          = time.Second
	appleSessionRemoval        = 1500 * time.Millisecond
	appleCooldownMu            sync.Mutex
	loginCheckClosedByTarget   = make(map[string]time.Time)
	appleSessionClosedByTarget = make(map[string]time.Time)
)

func normalizeCooldownTarget(address string) string {
	address = strings.TrimSpace(address)
	if address == "" {
		return ""
	}
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return strings.ToLower(address)
	}
	return net.JoinHostPort(strings.ToLower(strings.TrimSuffix(host, ".")), port)
}

func recordTargetTimestampLocked(targets map[string]time.Time, target string, now time.Time) {
	if target == "" {
		return
	}
	if prev, ok := targets[target]; ok && prev.After(now) {
		return
	}
	if _, exists := targets[target]; !exists && len(targets) >= maxCooldownTargets {
		var oldestKey string
		var oldestTime time.Time
		for key, ts := range targets {
			if oldestKey == "" || ts.Before(oldestTime) {
				oldestKey = key
				oldestTime = ts
			}
		}
		if oldestKey != "" {
			delete(targets, oldestKey)
		}
	}
	targets[target] = now
}

func recordLoginCheckClose(address string, now time.Time) {
	target := normalizeCooldownTarget(address)
	if target == "" {
		return
	}
	appleCooldownMu.Lock()
	recordTargetTimestampLocked(loginCheckClosedByTarget, target, now)
	appleCooldownMu.Unlock()
}

func recordAppleSessionClose(address string, now time.Time) {
	target := normalizeCooldownTarget(address)
	if target == "" {
		return
	}
	appleCooldownMu.Lock()
	recordTargetTimestampLocked(appleSessionClosedByTarget, target, now)
	appleCooldownMu.Unlock()
}

func appleCooldownRemaining(address string, now time.Time) time.Duration {
	target := normalizeCooldownTarget(address)
	if target == "" {
		return 0
	}
	appleCooldownMu.Lock()
	loginClosed := loginCheckClosedByTarget[target]
	sessionClosed := appleSessionClosedByTarget[target]
	appleCooldownMu.Unlock()

	var wait time.Duration
	if !loginClosed.IsZero() {
		if remaining := loginClosed.Add(loginCheckRemoval).Sub(now); remaining > wait {
			wait = remaining
		}
	}
	if !sessionClosed.IsZero() {
		if remaining := sessionClosed.Add(appleSessionRemoval).Sub(now); remaining > wait {
			wait = remaining
		}
	}
	return wait
}

var (
	lookupDialIPAddr = net.DefaultResolver.LookupIPAddr
	dialTCPContext   = func(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
		return dialer.DialContext(ctx, "tcp", address)
	}
	dialStaggerDelay = 150 * time.Millisecond
)

func isPeerToPeerZone(zone string) bool {
	zone = strings.ToLower(strings.TrimSpace(zone))
	return strings.HasPrefix(zone, "awdl") || strings.HasPrefix(zone, "llw")
}

func dialAddrRank(addr netip.Addr) int {
	addr = addr.Unmap()
	if addr.Is4() {
		if fakeIPv4Prefix.Contains(addr) {
			return 5
		}
		if addr.IsLinkLocalUnicast() {
			return 4
		}
		if addr.IsPrivate() {
			return 0
		}
		return 1
	}
	if addr.IsLinkLocalUnicast() {
		return 3
	}
	return 2
}

func rankDialAddrs(addrs []net.IPAddr) []net.IPAddr {
	type rankedAddr struct {
		addr net.IPAddr
		rank int
	}
	candidates := make([]rankedAddr, 0, len(addrs))
	for _, item := range addrs {
		if isPeerToPeerZone(item.Zone) {
			continue
		}
		parsed, ok := netip.AddrFromSlice(item.IP)
		if !ok || !parsed.IsValid() {
			continue
		}
		candidates = append(candidates, rankedAddr{
			addr: item,
			rank: dialAddrRank(parsed),
		})
	}
	slices.SortStableFunc(candidates, func(a, b rankedAddr) int {
		return cmp.Compare(a.rank, b.rank)
	})
	ranked := make([]net.IPAddr, len(candidates))
	for i, item := range candidates {
		ranked[i] = item.addr
	}
	return ranked
}

func dialTCPAvoidingP2P(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
	if dialer == nil {
		dialer = &net.Dialer{}
	}
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return dialTCPContext(ctx, dialer, address)
	}
	trimmedHost := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmedHost == "" {
		return dialTCPContext(ctx, dialer, address)
	}
	if _, err := netip.ParseAddr(trimmedHost); err == nil {
		return dialTCPContext(ctx, dialer, address)
	}
	addrs, err := lookupDialIPAddr(ctx, trimmedHost)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return dialTCPContext(ctx, dialer, address)
	}
	ranked := rankDialAddrs(addrs)
	if len(ranked) == 0 {
		return dialTCPContext(ctx, dialer, address)
	}
	if len(ranked) == 1 {
		return dialTCPContext(ctx, dialer, net.JoinHostPort(ranked[0].String(), port))
	}

	dialCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	type dialResult struct {
		idx int
		err error
		won bool
	}

	var (
		mu     sync.Mutex
		done   bool
		winner net.Conn
	)

	results := make(chan dialResult, len(ranked))
	startAttempt := func(idx int) {
		target := net.JoinHostPort(ranked[idx].String(), port)
		go func() {
			conn, dialErr := dialTCPContext(dialCtx, dialer, target)
			won := false
			if dialErr == nil {
				mu.Lock()
				if !done {
					done = true
					winner = conn
					won = true
					mu.Unlock()
					cancel()
				} else {
					mu.Unlock()
					_ = conn.Close()
				}
			}
			results <- dialResult{idx: idx, err: dialErr, won: won}
		}()
	}

	stagger := dialStaggerDelay
	if stagger <= 0 {
		stagger = 150 * time.Millisecond
	}
	timer := time.NewTimer(stagger)
	defer timer.Stop()

	started := 0
	finished := 0
	var primaryErr error
	var firstErr error

	startAttempt(started)
	started++

	for finished < len(ranked) {
		var timerC <-chan time.Time
		if started < len(ranked) {
			timerC = timer.C
		}
		select {
		case res := <-results:
			finished++
			if res.won {
				mu.Lock()
				conn := winner
				winner = nil
				mu.Unlock()
				if conn != nil {
					return conn, nil
				}
			}
			if res.err != nil {
				if res.idx == 0 {
					primaryErr = res.err
				}
				if firstErr == nil {
					firstErr = res.err
				}
			}
			if started < len(ranked) && finished == started {
				timer.Stop()
				startAttempt(started)
				started++
				if started < len(ranked) {
					timer.Reset(stagger)
				}
			}
		case <-timerC:
			if started < len(ranked) {
				startAttempt(started)
				started++
				if started < len(ranked) {
					timer.Reset(stagger)
				}
			}
		case <-ctx.Done():
			cancel()
			mu.Lock()
			if !done {
				done = true
			} else if winner != nil {
				_ = winner.Close()
				winner = nil
			}
			mu.Unlock()
			return nil, ctx.Err()
		}
	}

	if primaryErr != nil {
		return nil, primaryErr
	}
	if firstErr != nil {
		return nil, firstErr
	}
	return nil, ctx.Err()
}

func connect(ctx context.Context, options *Options, logger *slog.Logger, attempt func(h *handshake) error) error {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	for {
		wait := appleCooldownRemaining(options.Address, time.Now())
		if wait <= 0 {
			break
		}
		timer := time.NewTimer(wait)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		}
	}
	dialer := net.Dialer{
		KeepAliveConfig: net.KeepAliveConfig{
			Enable:   true,
			Idle:     5 * time.Second,
			Interval: 5 * time.Second,
			Count:    3,
		},
		Control: func(network, address string, raw syscall.RawConn) error {
			return raw.Control(configureTCPSocket)
		},
	}
	var fallback securityFallback
	for {
		dialCtx := ctx
		var dialCancel context.CancelFunc
		if options.DialTimeout > 0 {
			dialCtx, dialCancel = context.WithTimeout(ctx, options.DialTimeout)
		}
		conn, err := dialTCPAvoidingP2P(dialCtx, &dialer, options.Address)
		if dialCancel != nil {
			dialCancel()
		}
		if err != nil {
			return err
		}
		if tcpConn, ok := conn.(*net.TCPConn); ok {
			_ = tcpConn.SetNoDelay(true)
		}
		logger.Debug("tcp connected", "local", conn.LocalAddr(), "remote", conn.RemoteAddr())
		stop := context.AfterFunc(ctx, func() {
			conn.Close()
		})
		err = attempt(&handshake{ctx: ctx, conn: conn, stream: newStream(conn), writer: outbox.NewWriter(conn), options: options, logger: logger, fallback: &fallback})
		if !stop() {
			err = E.Errors(ctx.Err(), err)
		}
		if err == nil {
			return nil
		}
		conn.Close()
		if !errors.Is(err, errSecurityFallback) || ctx.Err() != nil {
			return err
		}
		logger.Debug("retry with another security type", "error", err)
	}
}

func (h *handshake) negotiateVersion() error {
	banner, err := h.stream.bytes(12)
	if err != nil {
		return E.Cause(err, "read protocol version")
	}
	var server ProtocolVersion
	_, err = fmt.Sscanf(string(banner), "RFB %03d.%03d\n", &server.Major, &server.Minor)
	if err != nil {
		return E.New("rfb: server greeting ", strconv.Quote(string(banner)), " is not RFB")
	}
	dialect := DialectStandard
	var client ProtocolVersion
	switch {
	case server.apple():
		dialect = DialectApple
		client = ProtocolVersion{3, 889}
	case server.Major > 3 || server.Minor >= 8:
		client = ProtocolVersion{3, 8}
	case server.Minor >= 7:
		client = ProtocolVersion{3, 7}
	default:
		client = ProtocolVersion{3, 3}
	}
	err = h.writer.Write([][]byte{fmt.Appendf(nil, "RFB %s\n", client)})
	if err != nil {
		return err
	}
	h.info.Version = client
	h.info.Dialect = dialect
	h.logger.Debug("protocol version", "server", server.String(), "client", client.String())
	return nil
}

func (h *handshake) readReason() error {
	length, err := h.stream.u32()
	if err != nil {
		return err
	}
	reason, err := h.stream.bytes(int(min(length, 1<<16)))
	if err != nil {
		return err
	}
	return E.New(string(reason))
}

func (h *handshake) readSecurityTypes() error {
	if h.info.Version.Minor == 3 {
		securityType, err := h.stream.u32()
		if err != nil {
			return E.Cause(err, "read security type")
		}
		if securityType == 0 {
			return E.Cause(h.readReason(), "server refused the connection")
		}
		h.info.SecurityTypes = []SecurityType{SecurityType(securityType)}
		return nil
	}
	count, err := h.stream.u8()
	if err != nil {
		return E.Cause(err, "read security types")
	}
	if count == 0 {
		return E.Cause(h.readReason(), "server refused the connection")
	}
	offered, err := h.stream.bytes(int(count))
	if err != nil {
		return E.Cause(err, "read security types")
	}
	h.info.SecurityTypes = common.Map(offered, func(value byte) SecurityType {
		return SecurityType(value)
	})
	return nil
}

func (h *handshake) authenticate() error {
	preferred := h.options.Methods
	if len(preferred) == 0 {
		host, _, _ := net.SplitHostPort(h.options.Address)
		preferred = AccountMethods(host)
	}
	h.preferred = common.Filter(preferred, func(method Method) bool {
		return !slices.Contains(h.fallback.excluded, method)
	})
	err := h.readSecurityTypes()
	if err != nil {
		return err
	}
	h.method, err = h.chooseSecurityType()
	if h.kerberos != nil {
		defer h.kerberos.Close()
	}
	if err != nil {
		return err
	}
	h.info.SecurityType = carrier(h.method.Type)
	if h.info.Version.Minor != 3 && h.info.SecurityType != SecurityAppleRSA && h.info.SecurityType != SecurityAppleSRP {
		err = h.writer.Write([][]byte{{byte(h.info.SecurityType)}})
		if err != nil {
			return err
		}
	}
	h.logger.Debug("security", "offered", h.info.SecurityTypes, "selected", h.info.SecurityType)
	if h.info.SecurityType == SecurityVeNCrypt {
		h.method, err = h.chooseVeNCryptSubtype()
		if err != nil {
			return E.Cause(err, "authenticate with ", h.info.SecurityType)
		}
	}
	if h.selected != nil {
		h.selected(h.method.Type)
	}
	h.wrapKey, err = authenticators[h.method.Type](h)
	if err != nil {
		return E.Cause(err, "authenticate with ", h.info.SecurityType)
	}
	if h.method.Type == SecurityNone && h.info.Version.Minor < 8 {
		return nil
	}
	result, err := h.stream.u32()
	if err != nil {
		return E.Cause(err, "read security result")
	}
	return h.securityResult(result)
}

func (h *handshake) securityResult(result uint32) error {
	if result == 0 {
		return nil
	}
	cause := ErrAuthenticationFailed
	if h.method.Type == SecurityAskControl || h.method.Type == SecurityAskObserve {
		cause = ErrPermissionDenied
	}
	if h.info.Version.Minor == 8 {
		reason := h.readReason()
		if reason.Error() == "" {
			return cause
		}
		return E.Cause1(cause, reason)
	}
	if result == 1 {
		return cause
	}
	return E.Extend(cause, "result ", result)
}

func (h *handshake) initialize() error {
	clientInit := byte(1)
	if h.info.Dialect == DialectApple {
		// ScreenSharing adds 0x80 for its extension and 0x40 for session selection
		// (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
		// _RFBAuthenticateCore 0x1cc1407fc, 0x1cc1408b0, 0x1cc140998..0x1cc1409a4).
		clientInit = 0xc1
	}
	err := h.writer.Write([][]byte{{clientInit}})
	if err != nil {
		return err
	}
	header, err := h.stream.bytes(24)
	if err != nil {
		return E.Cause(err, "read ServerInit")
	}
	h.info.Width = int(binary.BigEndian.Uint16(header[0:]))
	h.info.Height = int(binary.BigEndian.Uint16(header[2:]))
	h.info.PixelFormat = parsePixelFormat(header[4:20])
	nameLength := binary.BigEndian.Uint32(header[20:])
	if nameLength > 1<<20 {
		return E.New("rfb: ServerInit name of ", nameLength, " bytes is over the 1 MiB limit")
	}
	name, err := h.stream.bytes(int(nameLength))
	if err != nil {
		return err
	}
	if h.info.Dialect == DialectApple && len(name) >= 22 && name[0] == 0 && name[1] == 0 {
		h.info.Extended = true
		h.info.Flags = binary.BigEndian.Uint32(name[2:])
		copy(h.info.Commands[:], name[6:22])
		name = name[22:]
	}
	h.info.Name = decodeName(name)
	h.logger.Debug("server init", "name", h.info.Name, "width", h.info.Width, "height", h.info.Height,
		"flags", fmt.Sprintf("%#x", h.info.Flags), "commands", fmt.Sprintf("%x", h.info.Commands))
	return nil
}

func decodeName(name []byte) string {
	if utf8.Valid(name) {
		return strings.TrimRight(string(name), "\x00")
	}
	return decodeLatin1(name)
}
