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
	quad100IPv6Address      = "fd7a:115c:a1e0::53"
	magicDNSMaxConcurrency  = 8
	quad100NegativeCacheTTL = 20 * time.Second
	localMDNSResolveTimeout = 400 * time.Millisecond
)

var (
	hotspotIPv4Prefix            = netip.MustParsePrefix("172.20.10.0/24")
	fakeIPv4Prefix               = netip.MustParsePrefix("198.18.0.0/15")
	quad100IPv6Addr              = netip.MustParseAddr(quad100IPv6Address)
	defaultQuad100DNSAddr        = net.JoinHostPort(quad100Address, "53")
	defaultQuad100IPv6DNSAddr    = net.JoinHostPort(quad100IPv6Address, "53")
	quad100DNSAddr               = defaultQuad100DNSAddr
	quad100IPv6DNSAddr           = defaultQuad100IPv6DNSAddr
	routePriorityGrace           = 100 * time.Millisecond
	lookupHost                   = net.DefaultResolver.LookupHost
	lookupIPAddr                 = net.DefaultResolver.LookupIPAddr
	tailnetSuffixLookup          = func(ctx context.Context) string { return discoverTailnetSuffix(ctx, nil) }
	localTailscaleInterfaceCheck func() bool
	quad100Now                   = time.Now
	listLocalInterfaces          = snapshotLocalInterfaces
	routeLocalSubnets            = activeDirectSubnets
	probeRFBRoute                = probeServer
	probeRDPRoute                = probeRDP
)

type quad100NegativeCacheKey struct {
	v4Server string
	v6Server string
	ifaceSig string
}

var quad100NegCache struct {
	mu    sync.Mutex
	key   quad100NegativeCacheKey
	until time.Time
}

func isTailscaleIP(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() {
		return false
	}
	if addr.Is4() {
		return tailscaleIPv4Prefix.Contains(addr) && addr != quad100Addr
	}
	if addr.Is6() {
		return tailscaleIPv6Prefix.Contains(addr) && addr != quad100IPv6Addr
	}
	return false
}

func isFakeIPAddr(addr netip.Addr) bool {
	addr = addr.Unmap()
	return addr.IsValid() && addr.Is4() && fakeIPv4Prefix.Contains(addr)
}

type localInterfaceSnapshot struct {
	name  string
	flags net.Flags
	addrs []netip.Addr
}

func snapshotLocalInterfaces() []localInterfaceSnapshot {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	snapshots := make([]localInterfaceSnapshot, 0, len(ifaces))
	for _, iface := range ifaces {
		if iface.Flags&(net.FlagUp|net.FlagRunning) != net.FlagUp|net.FlagRunning {
			continue
		}
		if iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		rawAddrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		addrs := make([]netip.Addr, 0, len(rawAddrs))
		for _, item := range rawAddrs {
			ipNet, ok := item.(*net.IPNet)
			if !ok {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addrs = append(addrs, addr.Unmap())
		}
		snapshots = append(snapshots, localInterfaceSnapshot{
			name:  iface.Name,
			flags: iface.Flags,
			addrs: addrs,
		})
	}
	return snapshots
}

func isTailscaleTunnelInterface(name string, flags net.Flags) bool {
	lower := strings.ToLower(name)
	if strings.HasPrefix(lower, "pdp_ip") {
		return false
	}
	return flags&net.FlagPointToPoint != 0 ||
		strings.HasPrefix(lower, "utun") ||
		strings.HasPrefix(lower, "tailscale")
}

func tailscaleInterfaceAddrsFromSnapshots(ifaces []localInterfaceSnapshot) []netip.Addr {
	var found []netip.Addr
	for _, iface := range ifaces {
		if iface.flags&(net.FlagUp|net.FlagRunning) != net.FlagUp|net.FlagRunning {
			continue
		}
		if iface.flags&net.FlagLoopback != 0 {
			continue
		}
		if strings.HasPrefix(strings.ToLower(iface.name), "pdp_ip") {
			continue
		}
		tunnel := isTailscaleTunnelInterface(iface.name, iface.flags)
		for _, addr := range iface.addrs {
			addr = addr.Unmap()
			if !isTailscaleIP(addr) {
				continue
			}
			if addr.Is4() && !tunnel {
				continue
			}
			found = append(found, addr)
		}
	}
	return found
}

func localTailscaleInterfaceAddrs() []netip.Addr {
	return tailscaleInterfaceAddrsFromSnapshots(listLocalInterfaces())
}

func detectLocalTailscaleInterface() bool {
	return len(localTailscaleInterfaceAddrs()) > 0
}

func hasLocalTailscaleInterface() bool {
	if localTailscaleInterfaceCheck != nil {
		return localTailscaleInterfaceCheck()
	}
	if quad100DNSAddr != defaultQuad100DNSAddr || quad100IPv6DNSAddr != defaultQuad100IPv6DNSAddr {
		return true
	}
	return detectLocalTailscaleInterface()
}

func currentQuad100NegativeCacheKey() quad100NegativeCacheKey {
	var sig string
	if localTailscaleInterfaceCheck != nil {
		if localTailscaleInterfaceCheck() {
			sig = "override:true"
		} else {
			sig = "override:false"
		}
	} else {
		addrs := localTailscaleInterfaceAddrs()
		if len(addrs) > 0 {
			parts := make([]string, len(addrs))
			for i, a := range addrs {
				parts[i] = a.String()
			}
			slices.Sort(parts)
			sig = strings.Join(parts, ",")
		}
	}
	return quad100NegativeCacheKey{
		v4Server: quad100DNSAddr,
		v6Server: quad100IPv6DNSAddr,
		ifaceSig: sig,
	}
}

func isQuad100NegativelyCached() bool {
	key := currentQuad100NegativeCacheKey()
	now := quad100Now()
	quad100NegCache.mu.Lock()
	defer quad100NegCache.mu.Unlock()
	return quad100NegCache.key == key && now.Before(quad100NegCache.until)
}

func noteQuad100Timeout(ctx context.Context) {
	if ctx.Err() != nil {
		return
	}
	key := currentQuad100NegativeCacheKey()
	until := quad100Now().Add(quad100NegativeCacheTTL)
	quad100NegCache.mu.Lock()
	quad100NegCache.key = key
	quad100NegCache.until = until
	quad100NegCache.mu.Unlock()
}

func clearQuad100NegativeCache() {
	quad100NegCache.mu.Lock()
	quad100NegCache.until = time.Time{}
	quad100NegCache.mu.Unlock()
}

func isTailscaleHost(host string) bool {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return false
	}
	if addr, err := netip.ParseAddr(trimmed); err == nil {
		return isTailscaleIP(addr.WithZone(""))
	}
	return isTailscaleDomain(trimmed)
}

func resolveRouteWithPriority(ctx context.Context, remoteProtocol int32, targets []string, trustedFingerprint string, checksOwnScreen bool) (RouteProbe, error) {
	type candidate struct {
		index            int
		host             string
		port             int32
		offSubnetPrivate bool
		p2p              bool
		tailscale        bool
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
			p2p:              isPeerToPeerHost(host),
			tailscale:        isTailscaleHost(host),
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
		p2p              bool
		tailscale        bool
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
			results <- outcome{pos: pos, index: entry.index, offSubnetPrivate: entry.offSubnetPrivate, p2p: entry.p2p, tailscale: entry.tailscale, probe: probe}
		}(pos, entry)
	}

	pending := make([]bool, len(candidates))
	for i := range pending {
		pending[i] = true
	}
	outcomeTier := func(item outcome) int {
		if !item.probe.ViaProxyTunnel {
			if item.p2p {
				return 2
			}
			if item.tailscale {
				return 1
			}
			return 0
		}
		if !item.offSubnetPrivate && !item.p2p {
			return 1
		}
		return 3
	}
	minPossibleTier := func(entry candidate) int {
		if entry.p2p {
			return 2
		}
		if entry.tailscale {
			return 1
		}
		// Off-subnet private LAN/mDNS candidates are intentionally excluded from
		// stalling a ready Tier-1 Tailscale/proxy route on away Wi-Fi or cellular
		// where the home LAN IP blackholes for the full grace window (see
		// TestResolveRouteDefaultGraceAndSurgeFakeIPNoStallOnOffSubnet). If a
		// multi-VLAN direct gateway route completes first, outcomeTier still awards Tier 0.
		if entry.offSubnetPrivate {
			return 3
		}
		return 0
	}
	isBetterOutcome := func(a, b outcome) bool {
		aTier, bTier := outcomeTier(a), outcomeTier(b)
		if aTier != bTier {
			return aTier < bTier
		}
		return a.pos < b.pos
	}
	hasPendingBetter := func(best outcome) bool {
		bestTier := outcomeTier(best)
		for i, isPending := range pending {
			if !isPending {
				continue
			}
			candidateTier := minPossibleTier(candidates[i])
			if candidateTier < bestTier || (candidateTier == bestTier && i < best.pos) {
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
	if isQuad100NegativelyCached() {
		return netip.Addr{}, false
	}
	if !strings.HasSuffix(fqdn, ".") {
		fqdn += "."
	}
	msg, ok, responded := exchangeDNSServer(ctx, quad100DNSAddr, fqdn, dnsmessage.TypeA)
	if responded {
		clearQuad100NegativeCache()
	}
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
	anyResponded := responded
	for _, server := range servers {
		msg6, ok6, responded6 := exchangeDNSServer(ctx, server, fqdn, dnsmessage.TypeAAAA)
		if responded6 {
			anyResponded = true
			clearQuad100NegativeCache()
		}
		if ok6 {
			if addr, found := extractTailscaleAAAA(msg6); found {
				return addr, true
			}
		}
		if responded6 {
			break
		}
	}
	if !anyResponded {
		noteQuad100Timeout(ctx)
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
	if isQuad100NegativelyCached() {
		return dnsmessage.Message{}, false
	}
	if msg, ok, responded := exchangeDNSServer(ctx, quad100DNSAddr, qname, qtype); ok || responded {
		clearQuad100NegativeCache()
		return msg, ok
	}
	msg, ok, responded := exchangeDNSServer(ctx, quad100IPv6DNSAddr, qname, qtype)
	if responded {
		clearQuad100NegativeCache()
		return msg, ok
	}
	noteQuad100Timeout(ctx)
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

func isPeerToPeerZone(zone string) bool {
	zone = strings.ToLower(strings.TrimSpace(zone))
	return strings.HasPrefix(zone, "awdl") || strings.HasPrefix(zone, "llw")
}

func isPeerToPeerHost(host string) bool {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return false
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil {
		return false
	}
	return isPeerToPeerZone(addr.Zone())
}

func isOffSubnetPrivateHost(host string, localSubnets []netip.Prefix) bool {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return false
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil {
		if localSubnets != nil && len(localSubnets) == 0 {
			normalized := normalizeHost(trimmed)
			if strings.HasSuffix(normalized, ".local") {
				return true
			}
		}
		return false
	}
	if isPeerToPeerZone(addr.Zone()) {
		return true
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

func resolveLocalLANIPv4(ctx context.Context, host string) (string, bool) {
	lookupCtx, cancel := context.WithTimeout(ctx, localMDNSResolveTimeout)
	addrs, err := lookupIPAddr(lookupCtx, host)
	cancel()
	if err != nil || len(addrs) == 0 {
		return "", false
	}
	localSubnets := routeLocalSubnets()
	var (
		offSubnetPrivate string
		fallback         string
	)
	for _, item := range addrs {
		if isPeerToPeerZone(item.Zone) {
			continue
		}
		addr, ok := netip.AddrFromSlice(item.IP)
		if !ok || !addr.IsValid() {
			continue
		}
		addr = addr.Unmap()
		if !addr.Is4() || addr.IsUnspecified() || addr.IsLoopback() ||
			addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() || addr.IsMulticast() ||
			isFakeIPAddr(addr) {
			continue
		}
		if addr.IsPrivate() {
			for _, prefix := range localSubnets {
				if prefix.Contains(addr) {
					return addr.String(), true
				}
			}
			if offSubnetPrivate == "" {
				offSubnetPrivate = addr.String()
			}
			continue
		}
		if fallback == "" {
			fallback = addr.String()
		}
	}
	if offSubnetPrivate != "" {
		return offSubnetPrivate, true
	}
	if fallback != "" {
		return fallback, true
	}
	return "", false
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
	if normalized == "" || normalized == "localhost" {
		return host
	}
	if strings.HasSuffix(normalized, ".local") {
		if ip, ok := resolveLocalLANIPv4(ctx, trimmed); ok {
			return ip
		}
		return host
	}
	if strings.Contains(normalized, ".") && !isTailscaleDomain(normalized) {
		return host
	}
	lookupCtx, cancel := context.WithTimeout(ctx, quad100DNSTimeout)
	addrs, err := lookupHost(lookupCtx, host)
	cancel()
	if err == nil && len(addrs) > 0 && !anyFakeIP(addrs) {
		return host
	}
	if !hasLocalTailscaleInterface() {
		return host
	}
	if isTailscaleDomain(host) {
		if addr, ok := lookupQuad100A(ctx, normalized); ok {
			return addr.String()
		}
		return host
	}
	if !strings.Contains(normalized, ".") {
		suffixCtx, suffixCancel := context.WithTimeout(ctx, quad100DNSTimeout)
		suffix := tailnetSuffixLookup(suffixCtx)
		suffixCancel()
		if suffix != "" {
			if addr, ok := lookupQuad100A(ctx, normalized+"."+suffix); ok {
				return addr.String()
			}
		}
	}
	return host
}
