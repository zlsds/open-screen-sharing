package media

import (
	"net"
	"net/netip"
	"testing"
)

func TestIsFakeIPv4(t *testing.T) {
	yes := []string{
		"198.18.0.1",
		"198.18.255.255",
		"198.19.0.1",
		"198.19.255.254",
		"::ffff:198.18.1.9",
	}
	for _, raw := range yes {
		if !isFakeIPv4(netip.MustParseAddr(raw)) {
			t.Errorf("isFakeIPv4(%q) = false, want true", raw)
		}
	}

	no := []string{
		"198.17.255.255",
		"198.20.0.1",
		"192.168.173.208",
		"100.64.0.1",
		"127.0.0.1",
		"fd7a:115c:a1e0::1",
	}
	for _, raw := range no {
		if isFakeIPv4(netip.MustParseAddr(raw)) {
			t.Errorf("isFakeIPv4(%q) = true, want false", raw)
		}
	}
	if isFakeIPv4(netip.Addr{}) {
		t.Error("isFakeIPv4(invalid) = true, want false")
	}
}

func TestSelectDirectInterface(t *testing.T) {
	ifaces := []interfaceCandidate{
		{
			index: 1,
			name:  "lo0",
			flags: net.FlagUp | net.FlagRunning | net.FlagLoopback,
			addrs: []netip.Prefix{netip.MustParsePrefix("127.0.0.1/8")},
		},
		{
			index: 2,
			name:  "utun0",
			flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
			addrs: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/15")}, // Surge TUN
		},
		{
			index: 3,
			name:  "en2",
			flags: 0, // Down interface must be ignored
			addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.99/24")},
		},
		{
			index: 4,
			name:  "en1",
			flags: net.FlagUp | net.FlagRunning,
			addrs: []netip.Prefix{netip.MustParsePrefix("192.168.0.10/16")},
		},
		{
			index: 5,
			name:  "en0",
			flags: net.FlagUp | net.FlagRunning,
			addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.12/24")},
		},
		{
			index: 6,
			name:  "utun4",
			flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
			addrs: []netip.Prefix{
				netip.MustParsePrefix("100.100.100.100/32"), // quad100 must be skipped
				netip.MustParsePrefix("100.64.1.5/32"),
				netip.MustParsePrefix("fd7a:115c:a1e0::53/128"), // quad100 v6 must be skipped
				netip.MustParsePrefix("fd7a:115c:a1e0::5/128"),
			},
		},
	}

	fakeLocal := netip.MustParseAddr("198.18.0.1")

	t.Run("LAN direct match prefers longest matching prefix on UP non-loopback non-FakeIP interface", func(t *testing.T) {
		ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("192.168.173.208"), ifaces)
		if !ok || ip != netip.MustParseAddr("192.168.173.12") || idx != 5 {
			t.Fatalf("got (%v, %d, %v), want (192.168.173.12, 5, true)", ip, idx, ok)
		}
	})

	t.Run("Tailscale IPv4 match works with /32 interface prefix", func(t *testing.T) {
		ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("100.100.12.34"), ifaces)
		if !ok || ip != netip.MustParseAddr("100.64.1.5") || idx != 6 {
			t.Fatalf("got (%v, %d, %v), want (100.64.1.5, 6, true)", ip, idx, ok)
		}
	})

	t.Run("Tailscale IPv6 match works with /128 interface prefix", func(t *testing.T) {
		ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("fd7a:115c:a1e0::42"), ifaces)
		if !ok || ip != netip.MustParseAddr("fd7a:115c:a1e0::5") || idx != 6 {
			t.Fatalf("got (%v, %d, %v), want (fd7a:115c:a1e0::5, 6, true)", ip, idx, ok)
		}
	})

	t.Run("FakeIP remote keeps existing behavior unchanged", func(t *testing.T) {
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("198.18.0.42"), ifaces); ok {
			t.Fatalf("expected no bypass for FakeIP remote, got (%v, %d)", ip, idx)
		}
	})

	t.Run("non-FakeIP local keeps existing behavior unchanged", func(t *testing.T) {
		if ip, idx, ok := selectDirectInterface(netip.MustParseAddr("192.168.173.12"), netip.MustParseAddr("192.168.173.208"), ifaces); ok {
			t.Fatalf("expected no bypass for real local IP, got (%v, %d)", ip, idx)
		}
	})

	t.Run("unmatched public IP returns false", func(t *testing.T) {
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("8.8.8.8"), ifaces); ok {
			t.Fatalf("expected no bypass for unmatched remote, got (%v, %d)", ip, idx)
		}
	})
}

func TestSelectDirectInterfaceCellularCGNATAndExcludedInterfaces(t *testing.T) {
	fakeLocal := netip.MustParseAddr("198.18.0.1")

	t.Run("ignores non-running interfaces", func(t *testing.T) {
		ifaces := []interfaceCandidate{
			{
				index: 10,
				name:  "en0",
				flags: net.FlagUp, // missing FlagRunning
				addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.12/24")},
			},
			{
				index: 11,
				name:  "utun4",
				flags: net.FlagUp | net.FlagPointToPoint, // missing FlagRunning
				addrs: []netip.Prefix{netip.MustParsePrefix("100.64.1.5/32")},
			},
		}
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("192.168.173.208"), ifaces); ok {
			t.Fatalf("expected non-running en0 to be skipped, got (%v, %d)", ip, idx)
		}
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("100.100.12.34"), ifaces); ok {
			t.Fatalf("expected non-running utun4 to be skipped, got (%v, %d)", ip, idx)
		}
	})

	t.Run("never matches cellular pdp_ip CGNAT as Tailscale or direct LAN", func(t *testing.T) {
		ifaces := []interfaceCandidate{
			{
				index: 20,
				name:  "pdp_ip0",
				flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
				addrs: []netip.Prefix{
					netip.MustParsePrefix("100.64.22.10/10"),
					netip.MustParsePrefix("100.64.22.10/32"),
					netip.MustParsePrefix("fd7a:115c:a1e0::9/128"),
					netip.MustParsePrefix("192.168.173.12/24"),
				},
			},
		}
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("100.100.12.34"), ifaces); ok {
			t.Fatalf("pdp_ip0 must never match Tailscale IPv4, got (%v, %d)", ip, idx)
		}
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("fd7a:115c:a1e0::42"), ifaces); ok {
			t.Fatalf("pdp_ip0 must never match Tailscale IPv6, got (%v, %d)", ip, idx)
		}
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("192.168.173.208"), ifaces); ok {
			t.Fatalf("pdp_ip0 must never match direct LAN, got (%v, %d)", ip, idx)
		}
	})

	t.Run("prefers utun Tailscale over cellular pdp_ip0 CGNAT and requires tunnel for 100.64/10", func(t *testing.T) {
		ifaces := []interfaceCandidate{
			{
				index: 20,
				name:  "pdp_ip0",
				flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
				addrs: []netip.Prefix{netip.MustParsePrefix("100.64.22.10/10")},
			},
			{
				index: 21,
				name:  "en0",
				flags: net.FlagUp | net.FlagRunning, // non-tunnel broadcast interface
				addrs: []netip.Prefix{netip.MustParsePrefix("100.64.99.1/32")},
			},
			{
				index: 22,
				name:  "tailscale0",
				flags: net.FlagUp | net.FlagRunning,
				addrs: []netip.Prefix{netip.MustParsePrefix("100.90.1.5/32")},
			},
		}
		ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("100.100.12.34"), ifaces)
		if !ok || ip != netip.MustParseAddr("100.90.1.5") || idx != 22 {
			t.Fatalf("got (%v, %d, %v), want (100.90.1.5, 22, true)", ip, idx, ok)
		}
	})

	t.Run("skips awdl, llw, ap, anpi for direct LAN matching", func(t *testing.T) {
		ifaces := []interfaceCandidate{
			{index: 30, name: "awdl0", flags: net.FlagUp | net.FlagRunning, addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.2/24")}},
			{index: 31, name: "llw0", flags: net.FlagUp | net.FlagRunning, addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.3/24")}},
			{index: 32, name: "ap1", flags: net.FlagUp | net.FlagRunning, addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.4/24")}},
			{index: 33, name: "anpi0", flags: net.FlagUp | net.FlagRunning, addrs: []netip.Prefix{netip.MustParsePrefix("192.168.173.5/24")}},
		}
		if ip, idx, ok := selectDirectInterface(fakeLocal, netip.MustParseAddr("192.168.173.208"), ifaces); ok {
			t.Fatalf("excluded LAN interface matched unexpectedly: (%v, %d)", ip, idx)
		}
	})
}
