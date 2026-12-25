package libsharing

import (
	"context"
	"math/rand/v2"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/sagernet/sing/common"
	"golang.org/x/net/dns/dnsmessage"
)

const (
	quad100IPv6Address        = "fd7a:115c:a1e0::53"
	defaultQuad100DNSAddr     = quad100Address + ":53"
	defaultQuad100IPv6DNSAddr = "[" + quad100IPv6Address + "]:53"
	magicDNSMaxConcurrency    = 8
	dialHostCacheTTL          = 8 * time.Second
	dialHostCacheMaxEntries   = 128
)

type dialHostCacheEntry struct {
	resolved  string
	expiresAt time.Time
}

var (
	hotspotIPv4Prefix          = netip.MustParsePrefix("172.20.10.0/24")
	fakeIPv4Prefix             = netip.MustParsePrefix("198.18.0.0/15")
	quad100IPv6Addr            = netip.MustParseAddr(quad100IPv6Address)
	quad100DNSAddr             = defaultQuad100DNSAddr
	quad100IPv6DNSAddr         = defaultQuad100IPv6DNSAddr
	routePriorityGrace         = 250 * time.Millisecond
	lookupHost                 = net.DefaultResolver.LookupHost
	tailnetSuffixLookup        = discoverTailnetSuffix
	routeLocalSubnets          = activeDirectSubnets
	hasLocalTailscaleInterface = defaultHasLocalTailscaleInterface
	probeRFBRoute              = probeServer
	probeRDPRoute              = probeRDP
	dialHostNow                = time.Now
	dialHostCacheMu            sync.Mutex
	dialHostCache              = make(map[string]dialHostCacheEntry)
)

func resolveRouteWithPriority(ctx context.Context, remoteProtocol int32, targets []string, trustedFingerprint string, checksOwnScreen bool) (RouteProbe, error) {
	type candidate struct {
		index            int
		host             string
		port             int32
		offSubnetPrivate bool
	}
	localSubnets := routeLocalSubnets()
	var candidates []candidate
	for index, target := range targets {
		host, portString, err := net.SplitHostPort(target)
		if err != nil {
			continue
		}
		port, err := strconv.Atoi(portString)
		if err != nil || port <= 0 || port > 65535 {
			continue
		}
		candidates = append(candidates, candidate{
			index:            index,
			host:             host,
			port:             int32(port),
			offSubnetPrivate: isOffSubnetPrivateHost(host, localSubnets),
		})
	}
	if len(candidates) == 0 {
		return RouteProbe{Probe: ServerProbe{Protocol: -1, ErrorCode: ErrorHostNotFound}}, ctx.Err()
	}

	probeGroupCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	type outcome struct {
		pos              int
		index            int
		offSubnetPrivate bool
		probe            ServerProbe
	}
	rfbProbe := probeRFBRoute
	rdpProbe := probeRDPRoute
	timeout := probeTimeout
	results := make(chan outcome, len(candidates))
	for pos, entry := range candidates {
		go func(pos int, entry candidate) {
			probeCtx, probeCancel := context.WithTimeout(probeGroupCtx, timeout)
			defer probeCancel()
			var probe ServerProbe
			if remoteProtocol == ProtocolRDP {
				probe = rdpProbe(probeCtx, entry.host, entry.port, checksOwnScreen, false)
			} else {
				probe = rfbProbe(probeCtx, entry.host, entry.port, checksOwnScreen)
			}
			results <- outcome{pos: pos, index: entry.index, offSubnetPrivate: entry.offSubnetPrivate, probe: probe}
		}(pos, entry)
	}

	pending := make([]bool, len(candidates))
	for i := range pending {
		pending[i] = true
	}
	outcomeTier := func(item outcome) int {
		if !item.probe.ViaProxyTunnel {
			return 0
		}
		if !item.offSubnetPrivate {
			return 1
		}
		return 2
	}
	isBetterOutcome := func(a, b outcome) bool {
		aTier, bTier := outcomeTier(a), outcomeTier(b)
		if aTier != bTier {
			return aTier < bTier
		}
		return a.pos < b.pos
	}
	hasPendingBetter := func(best outcome) bool {
		if outcomeTier(best) > 0 {
			for _, isPending := range pending {
				if isPending {
					return true
				}
			}
			return false
		}
		for i := 0; i < best.pos; i++ {
			if pending[i] && !candidates[i].offSubnetPrivate {
				return true
			}
		}
		return false
	}

	var (
		best           *outcome
		untrustedMatch *outcome
		failures       []outcome
		graceTimer     *time.Timer
		graceC         <-chan time.Time
	)
	defer func() {
		if graceTimer != nil {
			graceTimer.Stop()
		}
	}()

	for range len(candidates) {
		select {
		case result := <-results:
			pending[result.pos] = false
			if result.probe.ErrorCode == ErrorNone {
				if trustedFingerprint == "" || result.probe.Fingerprint == "" || strings.EqualFold(result.probe.Fingerprint, trustedFingerprint) {
					if best == nil || isBetterOutcome(result, *best) {
						copied := result
						best = &copied
					}
					if !hasPendingBetter(*best) {
						return RouteProbe{Index: int32(best.index), Probe: best.probe}, ctx.Err()
					}
					if graceTimer == nil {
						graceTimer = time.NewTimer(routePriorityGrace)
						graceC = graceTimer.C
					}
					continue
				}
				if untrustedMatch == nil || isBetterOutcome(result, *untrustedMatch) {
					copied := result
					copied.probe.ErrorCode = ErrorCertificateChanged
					untrustedMatch = &copied
				}
			} else {
				failures = append(failures, result)
			}
			if best != nil && !hasPendingBetter(*best) {
				return RouteProbe{Index: int32(best.index), Probe: best.probe}, ctx.Err()
			}
		case <-graceC:
			return RouteProbe{Index: int32(best.index), Probe: best.probe}, ctx.Err()
		case <-ctx.Done():
			return RouteProbe{Probe: failedProbe(candidates[0].port, ctx.Err())}, ctx.Err()
		}
	}
	if best != nil {
		return RouteProbe{Index: int32(best.index), Probe: best.probe}, ctx.Err()
	}
	if untrustedMatch != nil {
		return RouteProbe{Index: int32(untrustedMatch.index), Probe: untrustedMatch.probe}, ctx.Err()
	}
	common.SortBy(failures, func(item outcome) int { return item.index })
	for _, code := range []int32{ErrorOwnScreen, ErrorCertificateChanged, ErrorUnsupportedServer} {
		if index := slices.IndexFunc(failures, func(item outcome) bool { return item.probe.ErrorCode == code }); index >= 0 {
			return RouteProbe{Index: int32(failures[index].index), Probe: failures[index].probe}, ctx.Err()
		}
	}
	if index := slices.IndexFunc(failures, func(item outcome) bool {
		return item.probe.ErrorCode != ErrorNetwork && item.probe.ErrorCode != ErrorHostNotFound
	}); index >= 0 {
		return RouteProbe{Index: int32(failures[index].index), Probe: failures[index].probe}, ctx.Err()
	}
	return RouteProbe{Index: int32(failures[0].index), Probe: failures[0].probe}, ctx.Err()
}

func lookupQuad100A(ctx context.Context, fqdn string) (netip.Addr, bool) {
	if !canProbeQuad100() {
		return netip.Addr{}, false
	}
	if !strings.HasSuffix(fqdn, ".") {
		fqdn += "."
	}
	msg, ok, responded := exchangeDNSServer(ctx, quad100DNSAddr, fqdn, dnsmessage.TypeA)
	if ok {
		if addr, found := extractTailscaleA(msg); found {
			return addr, true
		}
	} else if responded && msg.RCode == dnsmessage.RCodeNameError {
		return netip.Addr{}, false
	}
	servers := []string{quad100IPv6DNSAddr}
	if responded {
		servers = []string{quad100DNSAddr}
	}
	for _, server := range servers {
		msg6, ok6, responded6 := exchangeDNSServer(ctx, server, fqdn, dnsmessage.TypeAAAA)
		if ok6 {
			if addr, found := extractTailscaleAAAA(msg6); found {
				return addr, true
			}
		}
		if responded6 {
			break
		}
	}
	return netip.Addr{}, false
}

func extractTailscaleA(msg dnsmessage.Message) (netip.Addr, bool) {
	for _, answer := range msg.Answers {
		if a, isA := answer.Body.(*dnsmessage.AResource); isA {
			addr := netip.AddrFrom4(a.A)
			if tailscaleIPv4Prefix.Contains(addr) && addr != quad100Addr {
				return addr, true
			}
		}
	}
	return netip.Addr{}, false
}

func extractTailscaleAAAA(msg dnsmessage.Message) (netip.Addr, bool) {
	for _, answer := range msg.Answers {
		if aaaa, isAAAA := answer.Body.(*dnsmessage.AAAAResource); isAAAA {
			addr := netip.AddrFrom16(aaaa.AAAA).Unmap()
			if tailscaleIPv6Prefix.Contains(addr) && addr != quad100IPv6Addr {
				return addr, true
			}
		}
	}
	return netip.Addr{}, false
}

func exchangeQuad100DNS(ctx context.Context, qname string, qtype dnsmessage.Type) (dnsmessage.Message, bool) {
	if !canProbeQuad100() {
		return dnsmessage.Message{}, false
	}
	if msg, ok, responded := exchangeDNSServer(ctx, quad100DNSAddr, qname, qtype); ok || responded {
		return msg, ok
	}
	msg, ok, _ := exchangeDNSServer(ctx, quad100IPv6DNSAddr, qname, qtype)
	return msg, ok
}

func exchangeDNSServer(ctx context.Context, server string, qname string, qtype dnsmessage.Type) (dnsmessage.Message, bool, bool) {
	name, err := dnsmessage.NewName(qname)
	if err != nil {
		return dnsmessage.Message{}, false, false
	}
	id := uint16(rand.Uint32())
	builder := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: id, RecursionDesired: true})
	builder.EnableCompression()
	if builder.StartQuestions() != nil || builder.Question(dnsmessage.Question{
		Name:  name,
		Type:  qtype,
		Class: dnsmessage.ClassINET,
	}) != nil {
		return dnsmessage.Message{}, false, false
	}
	packet, err := builder.Finish()
	if err != nil {
		return dnsmessage.Message{}, false, false
	}
	dnsCtx, cancel := context.WithTimeout(ctx, quad100DNSTimeout)
	defer cancel()
	conn, err := new(net.Dialer).DialContext(dnsCtx, "udp", server)
	if err != nil {
		return dnsmessage.Message{}, false, false
	}
	stop := context.AfterFunc(dnsCtx, func() { _ = conn.Close() })
	defer func() {
		stop()
		_ = conn.Close()
	}()
	if deadline, ok := dnsCtx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	if _, err := conn.Write(packet); err != nil {
		return dnsmessage.Message{}, false, false
	}
	var reply [1500]byte
	n, err := conn.Read(reply[:])
	if err != nil {
		return dnsmessage.Message{}, false, false
	}
	var parsed dnsmessage.Message
	if parsed.Unpack(reply[:n]) != nil || parsed.ID != id {
		return dnsmessage.Message{}, false, false
	}
	if !parsed.Authoritative || parsed.RCode != dnsmessage.RCodeSuccess {
		return parsed, false, true
	}
	return parsed, true, true
}

func isFakeIPv4Addr(addr net.Addr) bool {
	if addr == nil {
		return false
	}
	tcpAddr, ok := addr.(*net.TCPAddr)
	if !ok {
		return false
	}
	ip, ok := netip.AddrFromSlice(tcpAddr.IP)
	if !ok {
		return false
	}
	ip = ip.Unmap()
	return ip.Is4() && fakeIPv4Prefix.Contains(ip)
}

func isProxyTunnelConn(conn net.Conn) bool {
	if conn == nil {
		return false
	}
	return isFakeIPv4Addr(conn.LocalAddr()) || isFakeIPv4Addr(conn.RemoteAddr())
}

func isDirectPhysicalInterfaceName(name string) bool {
	for _, prefix := range []string{"ap", "awdl", "llw", "anpi", "pdp_ip"} {
		if strings.HasPrefix(name, prefix) {
			return false
		}
	}
	return true
}

// activeDirectSubnets returns the subnets bound to active, direct physical
// interfaces (excluding loopback, point-to-point/tunnel, FakeIP, Tailscale,
// and link-local addresses), matching IPv4Subnet.isPhysicalInterface in Swift.
// Returns nil if interface enumeration fails (callers fail open); returns a
// non-nil empty slice when enumeration succeeds with no physical LAN subnets
// (e.g. cellular-only connectivity).
func activeDirectSubnets() []netip.Prefix {
	ifaces, err := net.Interfaces()
	if err != nil || len(ifaces) == 0 {
		return nil
	}
	subnets := make([]netip.Prefix, 0)
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagRunning == 0 {
			continue
		}
		if iface.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
			continue
		}
		if !isDirectPhysicalInterfaceName(iface.Name) {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		isBridge := strings.HasPrefix(iface.Name, "bridge")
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
			if !addr.IsValid() || addr.IsLoopback() || addr.IsUnspecified() ||
				addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() || addr.IsMulticast() {
				continue
			}
			if addr.Is4() && (fakeIPv4Prefix.Contains(addr) || tailscaleIPv4Prefix.Contains(addr)) {
				continue
			}
			if addr.Is6() && tailscaleIPv6Prefix.Contains(addr) {
				continue
			}
			if isBridge && !(addr.Is4() && hotspotIPv4Prefix.Contains(addr)) {
				continue
			}
			ones, bits := ipNet.Mask.Size()
			if bits == 0 || ones == 0 {
				continue
			}
			if addr.Is4() && bits == 128 && ones >= 96 {
				ones -= 96
			}
			prefix := netip.PrefixFrom(addr, ones).Masked()
			if prefix.IsValid() {
				subnets = append(subnets, prefix)
			}
		}
	}
	return subnets
}

func isOffSubnetPrivateHost(host string, localSubnets []netip.Prefix) bool {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return false
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil {
		return false
	}
	if addr.IsLinkLocalUnicast() {
		return false
	}
	addr = addr.WithZone("").Unmap()
	if !addr.IsPrivate() {
		return false
	}
	if addr.Is6() && tailscaleIPv6Prefix.Contains(addr) {
		return false
	}
	if localSubnets == nil {
		return false
	}
	for _, prefix := range localSubnets {
		if prefix.Contains(addr) {
			return false
		}
	}
	return true
}

func anyFakeIP(addrs []string) bool {
	for _, raw := range addrs {
		addr, err := netip.ParseAddr(raw)
		if err != nil {
			continue
		}
		addr = addr.Unmap()
		if addr.Is4() && fakeIPv4Prefix.Contains(addr) {
			return true
		}
	}
	return false
}

func clearDialHostCache() {
	dialHostCacheMu.Lock()
	clear(dialHostCache)
	dialHostCacheMu.Unlock()
}

func lookupDialHostCache(key string) (string, bool) {
	now := dialHostNow()
	dialHostCacheMu.Lock()
	entry, ok := dialHostCache[key]
	if ok && !now.Before(entry.expiresAt) {
		delete(dialHostCache, key)
		ok = false
	}
	dialHostCacheMu.Unlock()
	if !ok {
		return "", false
	}
	return entry.resolved, true
}

func storeDialHostCache(key, resolved string) {
	now := dialHostNow()
	dialHostCacheMu.Lock()
	if len(dialHostCache) >= dialHostCacheMaxEntries {
		for k, v := range dialHostCache {
			if !now.Before(v.expiresAt) {
				delete(dialHostCache, k)
			}
		}
		if len(dialHostCache) >= dialHostCacheMaxEntries {
			clear(dialHostCache)
		}
	}
	dialHostCache[key] = dialHostCacheEntry{
		resolved:  resolved,
		expiresAt: now.Add(dialHostCacheTTL),
	}
	dialHostCacheMu.Unlock()
}

func defaultHasLocalTailscaleInterface() bool {
	addresses, err := net.InterfaceAddrs()
	if err != nil {
		return true
	}
	for _, item := range addresses {
		ipNet, ok := item.(*net.IPNet)
		if !ok {
			continue
		}
		addr, ok := netip.AddrFromSlice(ipNet.IP)
		if !ok {
			continue
		}
		addr = addr.Unmap()
		if addr.Is4() && tailscaleIPv4Prefix.Contains(addr) && addr != quad100Addr {
			return true
		}
		if addr.Is6() && tailscaleIPv6Prefix.Contains(addr) && addr != quad100IPv6Addr {
			return true
		}
	}
	return false
}

func canProbeQuad100() bool {
	if quad100DNSAddr != defaultQuad100DNSAddr || quad100IPv6DNSAddr != defaultQuad100IPv6DNSAddr {
		return true
	}
	return hasLocalTailscaleInterface()
}

func resolveDialHost(ctx context.Context, host string) string {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return host
	}
	if _, err := netip.ParseAddr(trimmed); err == nil {
		return host
	}
	normalized := normalizeHost(host)
	if normalized == "" || normalized == "localhost" || strings.HasSuffix(normalized, ".local") {
		return host
	}
	if strings.Contains(normalized, ".") && !isTailscaleDomain(normalized) {
		return host
	}
	if cached, hit := lookupDialHostCache(normalized); hit {
		if cached != "" {
			return cached
		}
		return host
	}
	lookupCtx, cancel := context.WithTimeout(ctx, quad100DNSTimeout)
	addrs, err := lookupHost(lookupCtx, host)
	cancel()
	if err == nil && len(addrs) > 0 && !anyFakeIP(addrs) {
		storeDialHostCache(normalized, "")
		return host
	}
	if !canProbeQuad100() {
		return host
	}
	if isTailscaleDomain(host) {
		if addr, ok := lookupQuad100A(ctx, normalized); ok {
			resolved := addr.String()
			storeDialHostCache(normalized, resolved)
			return resolved
		}
		return host
	}
	if !strings.Contains(normalized, ".") {
		suffixCtx, suffixCancel := context.WithTimeout(ctx, quad100DNSTimeout)
		suffix := tailnetSuffixLookup(suffixCtx)
		suffixCancel()
		if suffix != "" {
			if addr, ok := lookupQuad100A(ctx, normalized+"."+suffix); ok {
				resolved := addr.String()
				storeDialHostCache(normalized, resolved)
				return resolved
			}
		}
	}
	return host
}
