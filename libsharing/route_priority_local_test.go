package libsharing

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"
)

func TestIsPeerToPeerZone(t *testing.T) {
	cases := []struct {
		zone string
		want bool
	}{
		{zone: "awdl0", want: true},
		{zone: "AWDL0", want: true},
		{zone: "awdl1", want: true},
		{zone: "llw0", want: true},
		{zone: "LLW0", want: true},
		{zone: " en0 ", want: false},
		{zone: "en0", want: false},
		{zone: "en1", want: false},
		{zone: "utun0", want: false},
		{zone: "", want: false},
	}
	for _, tc := range cases {
		if got := isPeerToPeerZone(tc.zone); got != tc.want {
			t.Fatalf("isPeerToPeerZone(%q) = %v, want %v", tc.zone, got, tc.want)
		}
	}
}

func TestIsOffSubnetPrivateHostTreatsP2PZoneAsOffSubnet(t *testing.T) {
	homeSubnets := []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}

	cases := []struct {
		name    string
		host    string
		subnets []netip.Prefix
		want    bool
	}{
		{name: "awdl0 link-local IPv6", host: "fe80::1%awdl0", subnets: homeSubnets, want: true},
		{name: "bracketed awdl0 link-local IPv6", host: "[fe80::1%awdl0]", subnets: homeSubnets, want: true},
		{name: "uppercase AWDL0 link-local IPv6", host: "fe80::1%AWDL0", subnets: homeSubnets, want: true},
		{name: "llw0 link-local IPv6", host: "fe80::1%llw0", subnets: homeSubnets, want: true},
		{name: "awdl0 even with nil subnets", host: "fe80::1%awdl0", subnets: nil, want: true},
		{name: "en0 link-local IPv6 stays local", host: "fe80::1%en0", subnets: homeSubnets, want: false},
		{name: "bracketed en0 link-local IPv6 stays local", host: "[fe80::1%en0]", subnets: homeSubnets, want: false},
		{name: "en1 link-local IPv6 stays local", host: "fe80::1%en1", subnets: homeSubnets, want: false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := isOffSubnetPrivateHost(tc.host, tc.subnets); got != tc.want {
				t.Fatalf("isOffSubnetPrivateHost(%q, %v) = %v, want %v", tc.host, tc.subnets, got, tc.want)
			}
		})
	}
}

func TestResolveDialHostDotLocalPrefersConcreteLANIPv4(t *testing.T) {
	origLookupIPAddr := lookupIPAddr
	origLookupHost := lookupHost
	t.Cleanup(func() {
		lookupIPAddr = origLookupIPAddr
		lookupHost = origLookupHost
	})

	var lookupHostCalls atomic.Int32
	lookupHost = func(ctx context.Context, host string) ([]string, error) {
		lookupHostCalls.Add(1)
		return nil, errors.New("lookupHost must not be called for .local")
	}

	t.Run("resolves .local to LAN IPv4 ignoring awdl0, llw0, en0 link-local, and FakeIP", func(t *testing.T) {
		var sawDeadline bool
		lookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			if deadline, ok := ctx.Deadline(); ok {
				remaining := time.Until(deadline)
				sawDeadline = remaining > 0 && remaining <= localMDNSResolveTimeout+50*time.Millisecond
			}
			if host != "Zengs-MacBook-Pro.local" {
				t.Fatalf("unexpected lookupIPAddr host %q", host)
			}
			return []net.IPAddr{
				{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
				{IP: net.ParseIP("fe80::2"), Zone: "llw0"},
				{IP: net.ParseIP("fe80::3"), Zone: "en0"},
				{IP: net.ParseIP("198.18.0.42")},
				{IP: net.ParseIP("192.168.173.208")},
			}, nil
		}

		got := resolveDialHost(context.Background(), "Zengs-MacBook-Pro.local")
		if got != "192.168.173.208" {
			t.Fatalf("resolveDialHost(Zengs-MacBook-Pro.local) = %q, want 192.168.173.208", got)
		}
		if !sawDeadline {
			t.Fatal("expected lookupIPAddr context to carry bounded localMDNSResolveTimeout deadline")
		}
	})

	t.Run("prefers private LAN IPv4 over non-private IPv4 and FakeIP", func(t *testing.T) {
		lookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return []net.IPAddr{
				{IP: net.ParseIP("198.18.1.9")},
				{IP: net.ParseIP("100.64.0.22")},
				{IP: net.ParseIP("10.0.1.50")},
			}, nil
		}

		got := resolveDialHost(context.Background(), "Zengs-MacBook-Pro.LOCAL.")
		if got != "10.0.1.50" {
			t.Fatalf("resolveDialHost(Zengs-MacBook-Pro.LOCAL.) = %q, want 10.0.1.50", got)
		}
	})

	t.Run("returns hostname untouched when only awdl0, link-local, loopback, or FakeIP exist", func(t *testing.T) {
		lookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return []net.IPAddr{
				{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
				{IP: net.ParseIP("fe80::2"), Zone: "llw0"},
				{IP: net.ParseIP("fe80::3"), Zone: "en0"},
				{IP: net.ParseIP("127.0.0.1")},
				{IP: net.ParseIP("169.254.10.20")},
				{IP: net.ParseIP("198.18.0.12")},
				{IP: net.ParseIP("198.19.255.254")},
			}, nil
		}

		got := resolveDialHost(context.Background(), "Zengs-MacBook-Pro.local")
		if got != "Zengs-MacBook-Pro.local" {
			t.Fatalf("resolveDialHost(Zengs-MacBook-Pro.local) = %q, want unchanged", got)
		}
	})

	t.Run("returns hostname untouched on lookup error", func(t *testing.T) {
		lookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return nil, context.DeadlineExceeded
		}

		got := resolveDialHost(context.Background(), "Zengs-MacBook-Pro.local")
		if got != "Zengs-MacBook-Pro.local" {
			t.Fatalf("resolveDialHost(Zengs-MacBook-Pro.local) = %q, want unchanged", got)
		}
	})

	if calls := lookupHostCalls.Load(); calls != 0 {
		t.Fatalf("expected 0 lookupHost calls for .local hosts, got %d", calls)
	}
}

func TestLocalTailscaleInterfaceAddrsExcludesCellularCGNAT(t *testing.T) {
	origList := listLocalInterfaces
	origCheck := localTailscaleInterfaceCheck
	origV4, origV6 := quad100DNSAddr, quad100IPv6DNSAddr
	t.Cleanup(func() {
		listLocalInterfaces = origList
		localTailscaleInterfaceCheck = origCheck
		quad100DNSAddr = origV4
		quad100IPv6DNSAddr = origV6
	})
	localTailscaleInterfaceCheck = nil
	quad100DNSAddr = defaultQuad100DNSAddr
	quad100IPv6DNSAddr = defaultQuad100IPv6DNSAddr

	t.Run("cellular pdp_ip0 CGNAT, non-running utun, and non-tunnel en0 do not count as Tailscale", func(t *testing.T) {
		listLocalInterfaces = func() []localInterfaceSnapshot {
			return []localInterfaceSnapshot{
				{
					name:  "pdp_ip0",
					flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
					addrs: []netip.Addr{
						netip.MustParseAddr("100.64.22.10"),
						netip.MustParseAddr("fd7a:115c:a1e0::9"),
					},
				},
				{
					name:  "en0",
					flags: net.FlagUp | net.FlagRunning,
					addrs: []netip.Addr{netip.MustParseAddr("100.64.99.5")},
				},
				{
					name:  "utun3",
					flags: net.FlagUp | net.FlagPointToPoint, // not FlagRunning
					addrs: []netip.Addr{netip.MustParseAddr("100.80.1.2")},
				},
				{
					name:  "lo0",
					flags: net.FlagUp | net.FlagRunning | net.FlagLoopback,
					addrs: []netip.Addr{netip.MustParseAddr("100.80.1.3")},
				},
			}
		}

		if got := localTailscaleInterfaceAddrs(); len(got) != 0 {
			t.Fatalf("localTailscaleInterfaceAddrs() = %v, want empty", got)
		}
		if hasLocalTailscaleInterface() {
			t.Fatal("hasLocalTailscaleInterface() = true, want false on cellular-only CGNAT")
		}
		start := time.Now()
		if selfIP := queryQuad100SelfIP(context.Background()); selfIP.IsValid() {
			t.Fatalf("queryQuad100SelfIP() = %v, want invalid", selfIP)
		}
		if elapsed := time.Since(start); elapsed >= 100*time.Millisecond {
			t.Fatalf("queryQuad100SelfIP stalled %v on cellular-only CGNAT", elapsed)
		}
	})

	t.Run("running utun and tailscale interfaces are recognized and used by queryQuad100SelfIP", func(t *testing.T) {
		wantUTun := netip.MustParseAddr("100.99.8.7")
		wantTS := netip.MustParseAddr("100.99.8.8")
		listLocalInterfaces = func() []localInterfaceSnapshot {
			return []localInterfaceSnapshot{
				{
					name:  "pdp_ip0",
					flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
					addrs: []netip.Addr{netip.MustParseAddr("100.64.22.10")},
				},
				{
					name:  "utun4",
					flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
					addrs: []netip.Addr{wantUTun},
				},
				{
					name:  "tailscale0",
					flags: net.FlagUp | net.FlagRunning,
					addrs: []netip.Addr{wantTS},
				},
			}
		}

		got := localTailscaleInterfaceAddrs()
		if len(got) != 2 || got[0] != wantUTun || got[1] != wantTS {
			t.Fatalf("localTailscaleInterfaceAddrs() = %v, want [%v %v]", got, wantUTun, wantTS)
		}
		if !hasLocalTailscaleInterface() {
			t.Fatal("hasLocalTailscaleInterface() = false, want true")
		}
		selfIP := queryQuad100SelfIP(context.Background())
		if selfIP != wantUTun && selfIP != wantTS {
			t.Fatalf("queryQuad100SelfIP() = %v, want %v or %v", selfIP, wantUTun, wantTS)
		}
	})
}

func TestResolveRouteWithPriorityDemotesAWDLBelowDirectAndProxyTunnel(t *testing.T) {
	origProbe := probeRFBRoute
	origGrace := routePriorityGrace
	origSubnets := routeLocalSubnets
	t.Cleanup(func() {
		probeRFBRoute = origProbe
		routePriorityGrace = origGrace
		routeLocalSubnets = origSubnets
	})
	routePriorityGrace = 200 * time.Millisecond

	t.Run("direct LAN (Tier 0) beats faster direct awdl0 (Tier 2)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "fe80::1%awdl0":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			case "192.168.173.208":
				select {
				case <-time.After(35 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"[fe80::1%awdl0]:5900", "192.168.173.208:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
			t.Fatalf("expected direct LAN index 1 to beat direct awdl0 index 0, got index=%d probe=%+v", res.Index, res.Probe)
		}
	})

	t.Run("proxied Tailscale (Tier 1) beats faster direct llw0 (Tier 2)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "fe80::1%llw0":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			case "mac-mini.tailnet.ts.net":
				select {
				case <-time.After(35 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"[fe80::1%llw0]:5900", "mac-mini.tailnet.ts.net:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
			t.Fatalf("expected Tier 1 Tailscale index 1 to beat Tier 2 direct llw0 index 0, got index=%d probe=%+v", res.Index, res.Probe)
		}
	})

	t.Run("Tier 1 returns immediately without waiting for hanging awdl0 (Tier 2)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			if host == "mac-mini.tailnet.ts.net" {
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			}
			<-ctx.Done()
			return failedProbe(port, ctx.Err())
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"[fe80::1%awdl0]:5900", "mac-mini.tailnet.ts.net:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
			t.Fatalf("expected Tier 1 index 1, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed >= 80*time.Millisecond {
			t.Fatalf("expected immediate return without waiting for awdl0, took %v", elapsed)
		}
	})

	t.Run("direct awdl0 (Tier 2) beats proxied off-subnet private (Tier 3)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "192.168.173.208":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: true}
			case "fe80::1%awdl0":
				select {
				case <-time.After(35 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"192.168.173.208:5900", "[fe80::1%awdl0]:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
			t.Fatalf("expected direct awdl0 index 1 (Tier 2) to beat proxied off-subnet index 0 (Tier 3), got index=%d probe=%+v", res.Index, res.Probe)
		}
	})

	t.Run("fast direct off-subnet route wins Tier 0 over proxy route without stalling away Wi-Fi", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "192.168.173.208":
				// Multi-VLAN direct gateway responds immediately -> Tier 0
				return ServerProbe{
					Protocol:       ProtocolRFB,
					Port:           port,
					ErrorCode:      ErrorNone,
					ViaProxyTunnel: false,
				}
			case "100.64.0.22":
				select {
				case <-time.After(35 * time.Millisecond):
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
				return ServerProbe{
					Protocol:       ProtocolRFB,
					Port:           port,
					ErrorCode:      ErrorNone,
					ViaProxyTunnel: true,
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"100.64.0.22:5900", "192.168.173.208:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 || res.Probe.ViaProxyTunnel {
			t.Fatalf("expected direct off-subnet index 1 (Tier 0) to win, got index=%d probe=%+v", res.Index, res.Probe)
		}
	})
}

func TestResolveLocalLANIPv4PrefersOnSubnetOverVMBridge(t *testing.T) {
	origLookupIPAddr := lookupIPAddr
	origSubnets := routeLocalSubnets
	t.Cleanup(func() {
		lookupIPAddr = origLookupIPAddr
		routeLocalSubnets = origSubnets
	})

	routeLocalSubnets = func() []netip.Prefix {
		return []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}
	}

	t.Run("prefers on-subnet private IPv4 over earlier VM bridge private IPv4", func(t *testing.T) {
		lookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return []net.IPAddr{
				{IP: net.ParseIP("192.168.64.1")},    // UTM/vmnet bridge
				{IP: net.ParseIP("10.211.55.2")},     // Parallels bridge
				{IP: net.ParseIP("192.168.173.208")}, // Actual LAN en0
			}, nil
		}

		got, ok := resolveLocalLANIPv4(context.Background(), "MacBook-Pro.local")
		if !ok || got != "192.168.173.208" {
			t.Fatalf("resolveLocalLANIPv4() = (%q, %v), want (192.168.173.208, true)", got, ok)
		}
	})

	t.Run("falls back to first off-subnet private IPv4 when none match local subnets", func(t *testing.T) {
		lookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return []net.IPAddr{
				{IP: net.ParseIP("100.64.0.22")},  // non-private
				{IP: net.ParseIP("192.168.64.1")}, // first off-subnet private
				{IP: net.ParseIP("10.211.55.2")},  // second off-subnet private
			}, nil
		}

		got, ok := resolveLocalLANIPv4(context.Background(), "MacBook-Pro.local")
		if !ok || got != "192.168.64.1" {
			t.Fatalf("resolveLocalLANIPv4() = (%q, %v), want (192.168.64.1, true)", got, ok)
		}
	})
}

func TestResolveRouteWithPriorityNativeTailscaleTier1(t *testing.T) {
	origProbe := probeRFBRoute
	origGrace := routePriorityGrace
	origSubnets := routeLocalSubnets
	t.Cleanup(func() {
		probeRFBRoute = origProbe
		routePriorityGrace = origGrace
		routeLocalSubnets = origSubnets
	})
	routePriorityGrace = 200 * time.Millisecond

	t.Run("at home direct LAN (Tier 0) beats faster native Tailscale .ts.net (Tier 1)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "mac.tailnet.ts.net":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			case "192.168.173.208":
				select {
				case <-time.After(35 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"mac.tailnet.ts.net:5900", "192.168.173.208:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
			t.Fatalf("expected direct LAN index 1 to beat native Tailscale index 0, got index=%d probe=%+v", res.Index, res.Probe)
		}
	})

	t.Run("at home direct LAN (Tier 0) beats faster native Tailscale IPv4 and IPv6 (Tier 1)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("192.168.173.17/24")}
		}
		for _, tsTarget := range []string{"100.64.0.22:5900", "[fd7a:115c:a1e0::22]:5900"} {
			probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
				if host == "192.168.173.208" {
					select {
					case <-time.After(35 * time.Millisecond):
						return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
					case <-ctx.Done():
						return failedProbe(port, ctx.Err())
					}
				}
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			}
			res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{tsTarget, "192.168.173.208:5900"}, "", false)
			if err != nil {
				t.Fatalf("ResolveRoute(%s) err: %v", tsTarget, err)
			}
			if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
				t.Fatalf("expected direct LAN index 1 to beat native Tailscale %s, got index=%d", tsTarget, res.Index)
			}
		}
	})

	t.Run("away from home native Tailscale returns immediately when home LAN is offSubnetPrivate", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			if host == "mac.tailnet.ts.net" {
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			}
			<-ctx.Done()
			return failedProbe(port, ctx.Err())
		}

		start := time.Now()
		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"mac.tailnet.ts.net:5900", "192.168.173.208:5900"}, "", false)
		elapsed := time.Since(start)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 0 {
			t.Fatalf("expected native Tailscale index 0, got index=%d probe=%+v", res.Index, res.Probe)
		}
		if elapsed >= 80*time.Millisecond {
			t.Fatalf("expected zero-wait immediate return (<80ms) for native Tailscale away from home, took %v", elapsed)
		}
	})

	t.Run("native Tailscale (Tier 1) beats faster direct AWDL (Tier 2)", func(t *testing.T) {
		routeLocalSubnets = func() []netip.Prefix {
			return []netip.Prefix{netip.MustParsePrefix("10.2.37.168/24")}
		}
		probeRFBRoute = func(ctx context.Context, host string, port int32, _ bool) ServerProbe {
			switch host {
			case "fe80::1%awdl0":
				return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
			case "mac.tailnet.ts.net":
				select {
				case <-time.After(35 * time.Millisecond):
					return ServerProbe{Protocol: ProtocolRFB, Port: port, ErrorCode: ErrorNone, ViaProxyTunnel: false}
				case <-ctx.Done():
					return failedProbe(port, ctx.Err())
				}
			default:
				return ServerProbe{Protocol: -1, Port: port, ErrorCode: ErrorNetwork}
			}
		}

		res, err := ResolveRoute(context.Background(), ProtocolRFB, []string{"[fe80::1%awdl0]:5900", "mac.tailnet.ts.net:5900"}, "", false)
		if err != nil {
			t.Fatalf("ResolveRoute err: %v", err)
		}
		if res.Probe.ErrorCode != ErrorNone || res.Index != 1 {
			t.Fatalf("expected native Tailscale index 1 (Tier 1) to beat direct AWDL index 0 (Tier 2), got index=%d", res.Index)
		}
	})
}
