package libsharing

import (
	"context"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func startFakeRFBServer(t *testing.T, delay time.Duration, hang bool) (string, int32) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	stop := make(chan struct{})
	t.Cleanup(func() {
		close(stop)
		_ = listener.Close()
	})
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				if hang {
					<-stop
					return
				}
				if delay > 0 {
					timer := time.NewTimer(delay)
					select {
					case <-timer.C:
					case <-stop:
						timer.Stop()
						return
					}
				}
				if _, err := conn.Write([]byte("RFB 003.008\n")); err != nil {
					return
				}
				var reply [12]byte
				if _, err := io.ReadFull(conn, reply[:]); err != nil {
					return
				}
				_, _ = conn.Write([]byte{1, 1})
			}(conn)
		}
	}()
	addr := listener.Addr().(*net.TCPAddr)
	return addr.IP.String(), int32(addr.Port)
}

func startClosedPort(t *testing.T) (string, int32) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := listener.Addr().(*net.TCPAddr)
	_ = listener.Close()
	return addr.IP.String(), int32(addr.Port)
}

func TestResolveRoutePrefersHigherPriorityWithinGraceWindow(t *testing.T) {
	lanHost, lanPort := startFakeRFBServer(t, 80*time.Millisecond, false)
	tsHost, tsPort := startFakeRFBServer(t, 0, false)

	targets := []string{
		net.JoinHostPort(lanHost, strconv.Itoa(int(lanPort))),
		net.JoinHostPort(tsHost, strconv.Itoa(int(tsPort))),
	}

	start := time.Now()
	result, err := ResolveRoute(context.Background(), ProtocolRFB, targets, "", false)
	elapsed := time.Since(start)
	if err != nil {
		t.Fatalf("ResolveRoute returned err: %v", err)
	}

	if result.Probe.ErrorCode != ErrorNone {
		t.Fatalf("expected successful probe, got %+v", result.Probe)
	}
	if result.Index != 0 {
		t.Fatalf("expected higher-priority LAN index 0 within grace window, got %d (elapsed=%v)", result.Index, elapsed)
	}
}

func TestResolveRouteFallsBackImmediatelyWhenHigherPriorityFails(t *testing.T) {
	deadHost, deadPort := startClosedPort(t)
	tsHost, tsPort := startFakeRFBServer(t, 0, false)

	targets := []string{
		net.JoinHostPort(deadHost, strconv.Itoa(int(deadPort))),
		net.JoinHostPort(tsHost, strconv.Itoa(int(tsPort))),
	}

	start := time.Now()
	result, err := ResolveRoute(context.Background(), ProtocolRFB, targets, "", false)
	elapsed := time.Since(start)
	if err != nil {
		t.Fatalf("ResolveRoute returned err: %v", err)
	}

	if result.Probe.ErrorCode != ErrorNone {
		t.Fatalf("expected fallback probe to succeed, got %+v", result.Probe)
	}
	if result.Index != 1 {
		t.Fatalf("expected fallback Tailscale index 1, got %d", result.Index)
	}
	if elapsed >= routePriorityGrace {
		t.Fatalf("expected immediate fallback after higher-priority failure, took %v (grace=%v)", elapsed, routePriorityGrace)
	}
}

func TestResolveRouteFallsBackAfterGraceWindowOnHangingLAN(t *testing.T) {
	hangHost, hangPort := startFakeRFBServer(t, 0, true)
	tsHost, tsPort := startFakeRFBServer(t, 0, false)

	targets := []string{
		net.JoinHostPort(hangHost, strconv.Itoa(int(hangPort))),
		net.JoinHostPort(tsHost, strconv.Itoa(int(tsPort))),
	}

	start := time.Now()
	result, err := ResolveRoute(context.Background(), ProtocolRFB, targets, "", false)
	elapsed := time.Since(start)
	if err != nil {
		t.Fatalf("ResolveRoute returned err: %v", err)
	}

	if result.Probe.ErrorCode != ErrorNone {
		t.Fatalf("expected fallback probe to succeed after grace window, got %+v", result.Probe)
	}
	if result.Index != 1 {
		t.Fatalf("expected fallback index 1 after grace expiry, got %d", result.Index)
	}
	if elapsed < routePriorityGrace-25*time.Millisecond || elapsed > time.Second {
		t.Fatalf("expected grace-window fallback around %v, took %v", routePriorityGrace, elapsed)
	}
}

func TestProbeTimeoutBoundsHangingServer(t *testing.T) {
	origTimeout := probeTimeout
	probeTimeout = 150 * time.Millisecond
	t.Cleanup(func() { probeTimeout = origTimeout })

	hangHost, hangPort := startFakeRFBServer(t, 0, true)

	for _, tc := range []struct {
		name string
		run  func(context.Context) ServerProbe
	}{
		{
			name: "ProbeServer",
			run: func(ctx context.Context) ServerProbe {
				p, _ := ProbeServer(ctx, hangHost, hangPort, false)
				return p
			},
		},
		{
			name: "ProbeRDPServer",
			run: func(ctx context.Context) ServerProbe {
				p, _ := ProbeRDPServer(ctx, hangHost, hangPort, false)
				return p
			},
		},
		{
			name: "ResolveRoute",
			run: func(ctx context.Context) ServerProbe {
				target := net.JoinHostPort(hangHost, strconv.Itoa(int(hangPort)))
				r, _ := ResolveRoute(ctx, ProtocolRFB, []string{target}, "", false)
				return r.Probe
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()

			start := time.Now()
			probe := tc.run(ctx)
			elapsed := time.Since(start)

			if probe.ErrorCode != ErrorNetwork {
				t.Fatalf("expected ErrorNetwork on timeout, got %+v", probe)
			}
			if elapsed > time.Second {
				t.Fatalf("expected bounded probe timeout around %v, took %v", probeTimeout, elapsed)
			}
		})
	}
}

func TestResolveDialHostPreservesHostnameOnSystemDNSAndFallsBackToMagicDNS(t *testing.T) {
	origLookup := lookupHost
	origV4, origV6 := quad100DNSAddr, quad100IPv6DNSAddr
	t.Cleanup(func() {
		lookupHost = origLookup
		quad100DNSAddr = origV4
		quad100IPv6DNSAddr = origV6
	})

	wantFallback := netip.MustParseAddr("100.64.0.42")
	magicServer := startMockMagicDNS(t, func(q dnsmessage.Question) []dnsmessage.Resource {
		if q.Type == dnsmessage.TypeA && strings.EqualFold(q.Name.String(), "fallback.tailnet.ts.net.") {
			return []dnsmessage.Resource{{
				Header: dnsmessage.ResourceHeader{
					Name:  q.Name,
					Type:  dnsmessage.TypeA,
					Class: dnsmessage.ClassINET,
					TTL:   60,
				},
				Body: &dnsmessage.AResource{A: wantFallback.As4()},
			}}
		}
		return nil
	})
	quad100DNSAddr = magicServer
	quad100IPv6DNSAddr = magicServer

	lookupHost = func(ctx context.Context, host string) ([]string, error) {
		switch host {
		case "dual.tailnet.ts.net":
			return []string{"fd7a:115c:a1e0::2", "100.64.0.9"}, nil
		case "v6only.tailnet.ts.net":
			return []string{"fd7a:115c:a1e0::7"}, nil
		default:
			return nil, context.DeadlineExceeded
		}
	}

	if got := resolveDialHost(context.Background(), "dual.tailnet.ts.net"); got != "dual.tailnet.ts.net" {
		t.Fatalf("expected hostname preserved on system DNS success, got %q", got)
	}
	if got := resolveDialHost(context.Background(), "v6only.tailnet.ts.net"); got != "v6only.tailnet.ts.net" {
		t.Fatalf("expected hostname preserved on IPv6-only system DNS success, got %q", got)
	}
	if got := resolveDialHost(context.Background(), "fallback.tailnet.ts.net"); got != wantFallback.String() {
		t.Fatalf("expected MagicDNS fallback IP %q on system DNS failure, got %q", wantFallback.String(), got)
	}
	if got := resolveDialHost(context.Background(), "my-mac.local"); got != "my-mac.local" {
		t.Fatalf("expected non-tailscale host unchanged, got %q", got)
	}
}

func TestResolveDialHostRejectsSurgeFakeIPAndFallsBackToMagicDNS(t *testing.T) {
	origLookup := lookupHost
	origV4, origV6 := quad100DNSAddr, quad100IPv6DNSAddr
	t.Cleanup(func() {
		lookupHost = origLookup
		quad100DNSAddr = origV4
		quad100IPv6DNSAddr = origV6
	})

	wantReal := netip.MustParseAddr("100.64.0.42")
	magicServer := startMockMagicDNS(t, func(q dnsmessage.Question) []dnsmessage.Resource {
		if q.Type == dnsmessage.TypeA && strings.HasSuffix(strings.ToLower(q.Name.String()), ".tailnet.ts.net.") {
			return []dnsmessage.Resource{{
				Header: dnsmessage.ResourceHeader{
					Name:  q.Name,
					Type:  dnsmessage.TypeA,
					Class: dnsmessage.ClassINET,
					TTL:   60,
				},
				Body: &dnsmessage.AResource{A: wantReal.As4()},
			}}
		}
		return nil
	})
	quad100DNSAddr = magicServer
	quad100IPv6DNSAddr = magicServer

	lookupHost = func(ctx context.Context, host string) ([]string, error) {
		switch host {
		case "fake18.tailnet.ts.net":
			return []string{"198.18.0.12"}, nil
		case "fake19.tailnet.ts.net":
			return []string{"198.19.255.254"}, nil
		case "fakemapped.tailnet.ts.net":
			return []string{"::ffff:198.18.1.9"}, nil
		case "mixedv4v6.tailnet.ts.net":
			return []string{"198.18.0.12", "fd7a:115c:a1e0::42"}, nil
		case "mixedv6v4.tailnet.ts.net":
			return []string{"fd7a:115c:a1e0::42", "198.18.0.12"}, nil
		case "mixedmapped.tailnet.ts.net":
			return []string{"fd7a:115c:a1e0::42", "::ffff:198.18.0.99"}, nil
		case "real.tailnet.ts.net":
			return []string{"100.64.0.99", "fd7a:115c:a1e0::42"}, nil
		default:
			return []string{"198.18.0.55"}, nil
		}
	}

	for _, host := range []string{
		"fake18.tailnet.ts.net",
		"fake19.tailnet.ts.net",
		"fakemapped.tailnet.ts.net",
		"mixedv4v6.tailnet.ts.net",
		"mixedv6v4.tailnet.ts.net",
		"mixedmapped.tailnet.ts.net",
	} {
		if got := resolveDialHost(context.Background(), host); got != wantReal.String() {
			t.Fatalf("resolveDialHost(%q) = %q, want Quad100 IP %q (must reject Surge 198.18.0.0/15 Fake-IP)", host, got, wantReal.String())
		}
	}
	if got := resolveDialHost(context.Background(), "real.tailnet.ts.net"); got != "real.tailnet.ts.net" {
		t.Fatalf("resolveDialHost(real.tailnet.ts.net) = %q, want hostname preserved", got)
	}
}

func TestResolveDialHostSingleLabelAndSkips(t *testing.T) {
	origLookup := lookupHost
	origSuffix := tailnetSuffixLookup
	origV4, origV6 := quad100DNSAddr, quad100IPv6DNSAddr
	t.Cleanup(func() {
		lookupHost = origLookup
		tailnetSuffixLookup = origSuffix
		quad100DNSAddr = origV4
		quad100IPv6DNSAddr = origV6
	})

	wantReal := netip.MustParseAddr("100.64.0.77")
	magicServer := startMockMagicDNS(t, func(q dnsmessage.Question) []dnsmessage.Resource {
		if q.Type == dnsmessage.TypeA && strings.EqualFold(q.Name.String(), "mac-mini.tailnet.ts.net.") {
			return []dnsmessage.Resource{{
				Header: dnsmessage.ResourceHeader{
					Name:  q.Name,
					Type:  dnsmessage.TypeA,
					Class: dnsmessage.ClassINET,
					TTL:   60,
				},
				Body: &dnsmessage.AResource{A: wantReal.As4()},
			}}
		}
		return nil
	})
	quad100DNSAddr = magicServer
	quad100IPv6DNSAddr = magicServer
	tailnetSuffixLookup = func(context.Context) string { return "tailnet.ts.net" }

	var lookupCalls atomic.Int32
	lookupHost = func(ctx context.Context, host string) ([]string, error) {
		lookupCalls.Add(1)
		switch host {
		case "mac-mini":
			return []string{"198.18.0.22"}, nil
		case "lan-box":
			return []string{"192.168.1.50"}, nil
		case "offline-mac":
			return nil, context.DeadlineExceeded
		case "vnc.example.com":
			return []string{"198.18.0.88"}, nil
		default:
			return nil, context.DeadlineExceeded
		}
	}

	// IP literals, localhost, and .local MUST skip lookupHost completely.
	for _, skip := range []string{"192.168.1.10", "100.64.0.1", "::1", "[fd7a:115c:a1e0::1]", "localhost", "LOCALHOST.", "studio.local"} {
		if got := resolveDialHost(context.Background(), skip); got != skip {
			t.Fatalf("resolveDialHost(%q) = %q, want unchanged", skip, got)
		}
	}
	if calls := lookupCalls.Load(); calls != 0 {
		t.Fatalf("expected 0 lookupHost calls for skipped hosts, got %d", calls)
	}

	// Single-label returning FakeIP resolves via tailnet suffix + Quad100.
	if got := resolveDialHost(context.Background(), "mac-mini"); got != wantReal.String() {
		t.Fatalf("resolveDialHost(mac-mini) = %q, want %q", got, wantReal.String())
	}
	// Single-label returning real LAN IP preserves hostname.
	if got := resolveDialHost(context.Background(), "lan-box"); got != "lan-box" {
		t.Fatalf("resolveDialHost(lan-box) = %q, want lan-box", got)
	}
	// Single-label failing system DNS and missing from Quad100 falls back safely to hostname.
	if got := resolveDialHost(context.Background(), "offline-mac"); got != "offline-mac" {
		t.Fatalf("resolveDialHost(offline-mac) = %q, want offline-mac", got)
	}
	// Multi-label non-Tailscale domains MUST skip the pointless 1.5s pre-lookup completely.
	beforeMultiCalls := lookupCalls.Load()
	if got := resolveDialHost(context.Background(), "vnc.example.com"); got != "vnc.example.com" {
		t.Fatalf("resolveDialHost(vnc.example.com) = %q, want vnc.example.com", got)
	}
	if calls := lookupCalls.Load() - beforeMultiCalls; calls != 0 {
		t.Fatalf("expected 0 lookupHost calls for multi-label non-Tailscale host, got %d", calls)
	}
}

func TestResolveRouteDeprioritizesProxyTunnelCandidates(t *testing.T) {
	origProbe := probeRFBRoute
	origGrace := routePriorityGrace
	t.Cleanup(func() {
		probeRFBRoute = origProbe
		routePriorityGrace = origGrace
	})
	routePriorityGrace = 180 * time.Millisecond

	t.Run("prefers slower non-tunnel candidate over faster higher-priority tunnel candidate", func(t *testing.T) {
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "tunnel.host":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			case "direct.host":
				select {
				case <-time.After(60 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"tunnel.host:5900", "direct.host:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone {
			t.Fatalf("expected successful probe, got %+v", res.Probe)
		}
		if res.Index != 1 || res.Probe.ViaProxyTunnel {
			t.Fatalf("expected non-tunnel index 1 to beat tunnel index 0, got index=%d tunnel=%v", res.Index, res.Probe.ViaProxyTunnel)
		}
	})

	t.Run("returns tunnel candidate immediately when other candidates fail", func(t *testing.T) {
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			if host == "tunnel.host" {
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			}
			return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"tunnel.host:5900", "dead.host:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 0 {
			t.Fatalf("expected tunnel index 0 fallback, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed >= routePriorityGrace {
			t.Fatalf("expected immediate return after non-tunnel failure, took %v (grace=%v)", elapsed, routePriorityGrace)
		}
	})

	t.Run("falls back to tunnel candidate after grace window if non-tunnel hangs", func(t *testing.T) {
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			if host == "tunnel.host" {
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			}
			<-ctx.Done()
			return failedProbe(port, ctx.Err())
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"tunnel.host:5900", "hang.host:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 0 {
			t.Fatalf("expected tunnel index 0 after grace expiry, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed < routePriorityGrace-30*time.Millisecond {
			t.Fatalf("returned before waiting grace window: elapsed=%v grace=%v", elapsed, routePriorityGrace)
		}
	})
}

func TestIsOffSubnetPrivateHost(t *testing.T) {
	awaySubnets := []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
	homeSubnets := []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}

	cases := []struct {
		name    string
		host    string
		subnets []netip.Prefix
		want    bool
	}{
		{name: "away private RFC1918 off-subnet", host: "192.168.173.208", subnets: awaySubnets, want: true},
		{name: "away private RFC1918 on-subnet", host: "10.2.37.50", subnets: awaySubnets, want: false},
		{name: "home private RFC1918 on-subnet", host: "192.168.173.208", subnets: homeSubnets, want: false},
		{name: "tailscale IPv4 CGNAT", host: "100.114.210.36", subnets: awaySubnets, want: false},
		{name: "tailscale IPv6 prefix", host: "fd7a:115c:a1e0::1234", subnets: awaySubnets, want: false},
		{name: "off-subnet ULA IPv6", host: "fd12:3456:789a::1", subnets: awaySubnets, want: true},
		{name: "zoned link-local IPv6", host: "fe80::1%en0", subnets: awaySubnets, want: false},
		{name: "fakeIPv4", host: "198.18.0.12", subnets: awaySubnets, want: false},
		{name: "public IPv4", host: "1.1.1.1", subnets: awaySubnets, want: false},
		{name: "hostname", host: "mac-mini.local", subnets: awaySubnets, want: false},
		{name: "nil subnets fails open", host: "192.168.173.208", subnets: nil, want: false},
		{name: "empty non-nil subnets cellular-only", host: "192.168.173.208", subnets: []netip.Prefix{}, want: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := isOffSubnetPrivateHost(tc.host, tc.subnets); got != tc.want {
				t.Fatalf("isOffSubnetPrivateHost(%q, %v) = %v, want %v", tc.host, tc.subnets, got, tc.want)
			}
		})
	}
}

func TestResolveRouteDeprioritizesOffSubnetPrivateOverTunnel(t *testing.T) {
	origProbe := probeRFBRoute
	origGrace := routePriorityGrace
	origSubnets := routeLocalSubnets
	t.Cleanup(func() {
		probeRFBRoute = origProbe
		routePriorityGrace = origGrace
		routeLocalSubnets = origSubnets
	})
	routePriorityGrace = 180 * time.Millisecond

	t.Run("away from home prefers Tailscale over faster off-subnet private IP via tunnel", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "192.168.173.208":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			case "100.114.210.36":
				select {
				case <-time.After(40 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"192.168.173.208:5900", "100.114.210.36:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone {
			t.Fatalf("expected successful probe, got %+v", res.Probe)
		}
		if res.Index != 1 {
			t.Fatalf("expected Tailscale index 1 to beat off-subnet private index 0 over tunnel, got index=%d", res.Index)
		}
	})

	t.Run("at home on-subnet direct LAN wins immediately", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "192.168.173.208":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			case "100.114.210.36":
				<-ctx.Done()
				return failedProbe(port, ctx.Err())
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"192.168.173.208:5900", "100.114.210.36:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 0 {
			t.Fatalf("expected direct on-subnet LAN index 0, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed >= routePriorityGrace {
			t.Fatalf("expected immediate return for direct on-subnet LAN, took %v (grace=%v)", elapsed, routePriorityGrace)
		}
	})

	t.Run("away from home falls back immediately to off-subnet private IP when Tailscale fails", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			if host == "192.168.173.208" {
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			}
			return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"192.168.173.208:5900", "100.114.210.36:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 0 {
			t.Fatalf("expected fallback to index 0, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed >= routePriorityGrace {
			t.Fatalf("expected immediate fallback after Tailscale failure, took %v (grace=%v)", elapsed, routePriorityGrace)
		}
	})

	t.Run("away from home falls back to off-subnet private IP after grace window when Tailscale hangs", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			if host == "192.168.173.208" {
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			}
			<-ctx.Done()
			return failedProbe(port, ctx.Err())
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"192.168.173.208:5900", "100.114.210.36:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 0 {
			t.Fatalf("expected fallback to index 0 after grace expiry, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed < routePriorityGrace-30*time.Millisecond {
			t.Fatalf("returned before waiting grace window: elapsed=%v grace=%v", elapsed, routePriorityGrace)
		}
	})

	t.Run("away from home prefers Tailscale IPv6 over off-subnet private IP via tunnel", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "192.168.173.208":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			case "fd7a:115c:a1e0::36":
				select {
				case <-time.After(40 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"192.168.173.208:5900", "[fd7a:115c:a1e0::36]:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute returned err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone {
			t.Fatalf("expected successful probe, got %+v", res.Probe)
		}
		if res.Index != 1 {
			t.Fatalf("expected Tailscale IPv6 index 1 to beat off-subnet private index 0 over tunnel, got index=%d", res.Index)
		}
	})
}

func startMockMagicDNS(t *testing.T, handler func(q dnsmessage.Question) []dnsmessage.Resource) string {
	t.Helper()
	return startMockMagicDNSWithRCode(t, func(q dnsmessage.Question) (dnsmessage.RCode, []dnsmessage.Resource) {
		return dnsmessage.RCodeSuccess, handler(q)
	})
}

func startMockMagicDNSWithRCode(t *testing.T, handler func(q dnsmessage.Question) (dnsmessage.RCode, []dnsmessage.Resource)) string {
	t.Helper()
	conn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	go func() {
		var buf [1500]byte
		for {
			n, addr, err := conn.ReadFrom(buf[:])
			if err != nil {
				return
			}
			var req dnsmessage.Message
			if err := req.Unpack(buf[:n]); err != nil || len(req.Questions) == 0 {
				continue
			}
			q := req.Questions[0]
			rcode, answers := handler(q)
			resp := dnsmessage.Message{
				Header: dnsmessage.Header{
					ID:            req.ID,
					Response:      true,
					Authoritative: true,
					RCode:         rcode,
				},
				Questions: req.Questions,
				Answers:   answers,
			}
			wire, err := resp.Pack()
			if err != nil {
				continue
			}
			_, _ = conn.WriteTo(wire, addr)
		}
	}()
	return conn.LocalAddr().String()
}

func TestLookupQuad100AFallsBackToIPv6MagicDNS(t *testing.T) {
	wantV6 := netip.MustParseAddr("fd7a:115c:a1e0::42")

	var v6Hits atomic.Int32
	v6Server := startMockMagicDNS(t, func(q dnsmessage.Question) []dnsmessage.Resource {
		v6Hits.Add(1)
		if q.Type == dnsmessage.TypeAAAA && strings.EqualFold(q.Name.String(), "mac.tailnet.ts.net.") {
			return []dnsmessage.Resource{{
				Header: dnsmessage.ResourceHeader{
					Name:  q.Name,
					Type:  dnsmessage.TypeAAAA,
					Class: dnsmessage.ClassINET,
					TTL:   60,
				},
				Body: &dnsmessage.AAAAResource{AAAA: wantV6.As16()},
			}}
		}
		return nil
	})

	origV4, origV6 := quad100DNSAddr, quad100IPv6DNSAddr
	t.Cleanup(func() {
		quad100DNSAddr = origV4
		quad100IPv6DNSAddr = origV6
	})

	// Case 1a: IPv4 MagicDNS responds authoritatively with no A record, then returns AAAA;
	// IPv6 MagicDNS must NOT be queried.
	v4AAAAServer := startMockMagicDNS(t, func(q dnsmessage.Question) []dnsmessage.Resource {
		if q.Type == dnsmessage.TypeAAAA && strings.EqualFold(q.Name.String(), "mac.tailnet.ts.net.") {
			return []dnsmessage.Resource{{
				Header: dnsmessage.ResourceHeader{
					Name:  q.Name,
					Type:  dnsmessage.TypeAAAA,
					Class: dnsmessage.ClassINET,
					TTL:   60,
				},
				Body: &dnsmessage.AAAAResource{AAAA: wantV6.As16()},
			}}
		}
		return nil
	})
	quad100DNSAddr = v4AAAAServer
	quad100IPv6DNSAddr = v6Server
	v6Hits.Store(0)

	got, ok := lookupQuad100A(context.Background(), "mac.tailnet.ts.net")
	if !ok || got != wantV6 {
		t.Fatalf("case 1a: expected %v, got %v (ok=%v)", wantV6, got, ok)
	}
	if hits := v6Hits.Load(); hits != 0 {
		t.Fatalf("case 1a: expected 0 IPv6 MagicDNS queries when IPv4 MagicDNS responded, got %d", hits)
	}

	// Case 1b: IPv4 MagicDNS responds authoritatively with NXDOMAIN on A; must return early
	// without querying AAAA or IPv6 MagicDNS (and exchangeQuad100DNS must also not fall through).
	var nxAAAAHits atomic.Int32
	nxV4Server := startMockMagicDNSWithRCode(t, func(q dnsmessage.Question) (dnsmessage.RCode, []dnsmessage.Resource) {
		if q.Type == dnsmessage.TypeAAAA {
			nxAAAAHits.Add(1)
		}
		return dnsmessage.RCodeNameError, nil
	})
	quad100DNSAddr = nxV4Server
	quad100IPv6DNSAddr = v6Server
	v6Hits.Store(0)

	if got, ok := lookupQuad100A(context.Background(), "mac.tailnet.ts.net"); ok {
		t.Fatalf("case 1b: expected NXDOMAIN miss, got %v", got)
	}
	if hits := nxAAAAHits.Load(); hits != 0 {
		t.Fatalf("case 1b: expected 0 AAAA queries after NXDOMAIN, got %d", hits)
	}
	if hits := v6Hits.Load(); hits != 0 {
		t.Fatalf("case 1b: expected 0 IPv6 MagicDNS queries after authoritative NXDOMAIN, got %d", hits)
	}
	if _, ok := exchangeQuad100DNS(context.Background(), "mac.tailnet.ts.net.", dnsmessage.TypeAAAA); ok {
		t.Fatal("case 1b: expected exchangeQuad100DNS to stop on authoritative NXDOMAIN")
	}
	if hits := v6Hits.Load(); hits != 0 {
		t.Fatalf("case 1b: expected exchangeQuad100DNS not to query IPv6 MagicDNS after authoritative response, got %d", hits)
	}

	// Case 2: IPv4 MagicDNS is unreachable (IPv6-only cellular), falls back to IPv6 MagicDNS AAAA.
	deadUDP, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	deadAddr := deadUDP.LocalAddr().String()
	_ = deadUDP.Close()

	quad100DNSAddr = deadAddr
	quad100IPv6DNSAddr = v6Server
	v6Hits.Store(0)

	got, ok = lookupQuad100A(context.Background(), "mac.tailnet.ts.net")
	if !ok || got != wantV6 {
		t.Fatalf("case 2: expected %v, got %v (ok=%v)", wantV6, got, ok)
	}
	if hits := v6Hits.Load(); hits == 0 {
		t.Fatal("case 2: expected fallback query to IPv6 MagicDNS")
	}
}

func TestExchangeDNSServerInstantCancel(t *testing.T) {
	// Blackhole UDP listener that never answers.
	conn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(40*time.Millisecond, cancel)

	start := time.Now()
	_, ok, responded := exchangeDNSServer(ctx, conn.LocalAddr().String(), "test.tailnet.ts.net.", dnsmessage.TypeA)
	elapsed := time.Since(start)
	if ok || responded {
		t.Fatalf("expected canceled exchange to fail, got ok=%v responded=%v", ok, responded)
	}
	if elapsed > 250*time.Millisecond {
		t.Fatalf("exchangeDNSServer took %v after ctx cancel (want instant unblock < 250ms, not %v timeout)", elapsed, quad100DNSTimeout)
	}
}

func TestSuggestTailscaleAddressesPreResolvesInParallelAndBounded(t *testing.T) {
	origV4, origV6 := quad100DNSAddr, quad100IPv6DNSAddr
	t.Cleanup(func() {
		quad100DNSAddr = origV4
		quad100IPv6DNSAddr = origV6
	})

	conn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })

	var inFlight, maxInFlight atomic.Int32
	go func() {
		var buf [1500]byte
		for {
			n, addr, err := conn.ReadFrom(buf[:])
			if err != nil {
				return
			}
			packet := append([]byte(nil), buf[:n]...)
			go func() {
				var req dnsmessage.Message
				if err := req.Unpack(packet); err != nil || len(req.Questions) == 0 {
					return
				}
				cur := inFlight.Add(1)
				for {
					prev := maxInFlight.Load()
					if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
						break
					}
				}
				time.Sleep(80 * time.Millisecond)
				inFlight.Add(-1)
				q := req.Questions[0]
				var answers []dnsmessage.Resource
				if q.Type == dnsmessage.TypeA {
					ip := netip.MustParseAddr("100.64.0.10")
					answers = []dnsmessage.Resource{{
						Header: dnsmessage.ResourceHeader{
							Name:  q.Name,
							Type:  dnsmessage.TypeA,
							Class: dnsmessage.ClassINET,
							TTL:   60,
						},
						Body: &dnsmessage.AResource{A: ip.As4()},
					}}
				}
				resp := dnsmessage.Message{
					Header: dnsmessage.Header{
						ID:            req.ID,
						Response:      true,
						Authoritative: true,
						RCode:         dnsmessage.RCodeSuccess,
					},
					Questions: req.Questions,
					Answers:   answers,
				}
				if wire, err := resp.Pack(); err == nil {
					_, _ = conn.WriteTo(wire, addr)
				}
			}()
		}
	}()
	quad100DNSAddr = conn.LocalAddr().String()
	quad100IPv6DNSAddr = conn.LocalAddr().String()

	var hosts []string
	for i := range 12 {
		hosts = append(hosts, "host"+strconv.Itoa(i)+".tailnet.ts.net")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 350*time.Millisecond)
	defer cancel()
	_, _ = SuggestTailscaleAddresses(ctx, ProtocolRFB, 5900, "test", hosts, "", "", "", "")
	peak := maxInFlight.Load()
	if peak < 2 {
		t.Fatalf("expected parallel pre-resolution of existing .ts.net hosts, max concurrent = %d", peak)
	}
	if peak > magicDNSMaxConcurrency {
		t.Fatalf("expected bounded concurrency <= %d, got peak %d", magicDNSMaxConcurrency, peak)
	}
}
