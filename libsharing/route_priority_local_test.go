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
