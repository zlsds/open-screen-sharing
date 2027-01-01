package rfb

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"sync"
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
		{zone: "  awdl0  ", want: true},
		{zone: "en0", want: false},
		{zone: "en1", want: false},
		{zone: "utun3", want: false},
		{zone: "bridge100", want: false},
		{zone: "", want: false},
	}
	for _, tc := range cases {
		if got := isPeerToPeerZone(tc.zone); got != tc.want {
			t.Fatalf("isPeerToPeerZone(%q) = %v, want %v", tc.zone, got, tc.want)
		}
	}
}

func TestRankDialAddrs(t *testing.T) {
	input := []net.IPAddr{
		{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
		{IP: net.ParseIP("fe80::2"), Zone: "LLW0"},
		{IP: net.ParseIP("fe80::3"), Zone: "en0"},
		{IP: net.ParseIP("169.254.1.2")},
		{IP: net.ParseIP("2001:db8::1")},
		{IP: net.ParseIP("100.64.0.10")},
		{IP: net.ParseIP("192.168.1.20")},
		{IP: net.ParseIP("fd7a:115c:a1e0::5")},
		{IP: net.ParseIP("fe80::4"), Zone: "en1"},
		{IP: net.ParseIP("10.0.0.5")},
		{IP: net.ParseIP("fe80::9"), Zone: "AWDL1"},
	}

	got := rankDialAddrs(input)
	want := []string{
		"192.168.1.20",
		"10.0.0.5",
		"100.64.0.10",
		"2001:db8::1",
		"fd7a:115c:a1e0::5",
		"fe80::3%en0",
		"fe80::4%en1",
		"169.254.1.2",
	}

	gotStrings := make([]string, len(got))
	for i, item := range got {
		gotStrings[i] = item.String()
	}
	if !slices.Equal(gotStrings, want) {
		t.Fatalf("rankDialAddrs() = %v, want %v", gotStrings, want)
	}

	onlyP2P := rankDialAddrs([]net.IPAddr{
		{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
		{IP: net.ParseIP("fe80::2"), Zone: "llw0"},
	})
	if len(onlyP2P) != 0 {
		t.Fatalf("rankDialAddrs(onlyP2P) = %v, want empty", onlyP2P)
	}
}

func TestDialAddrRankFakeIP(t *testing.T) {
	cases := []struct {
		addr string
		want int
	}{
		{"192.168.1.20", 0},
		{"100.64.0.10", 1},
		{"2001:db8::1", 2},
		{"fe80::3", 3},
		{"169.254.1.2", 4},
		{"198.18.0.42", 5},
		{"198.19.255.254", 5},
		{"::ffff:198.18.1.9", 5},
	}
	for _, tc := range cases {
		if got := dialAddrRank(netip.MustParseAddr(tc.addr)); got != tc.want {
			t.Fatalf("dialAddrRank(%q) = %d, want %d", tc.addr, got, tc.want)
		}
	}

	ranked := rankDialAddrs([]net.IPAddr{
		{IP: net.ParseIP("198.18.0.42")},
		{IP: net.ParseIP("fe80::3"), Zone: "en0"},
		{IP: net.ParseIP("2001:db8::1")},
		{IP: net.ParseIP("198.19.1.5")},
		{IP: net.ParseIP("100.64.0.10")},
		{IP: net.ParseIP("192.168.1.20")},
	})
	got := make([]string, len(ranked))
	for i, item := range ranked {
		got[i] = item.String()
	}
	want := []string{
		"192.168.1.20",
		"100.64.0.10",
		"2001:db8::1",
		"fe80::3%en0",
		"198.18.0.42",
		"198.19.1.5",
	}
	if !slices.Equal(got, want) {
		t.Fatalf("rankDialAddrs() = %v, want %v", got, want)
	}
}

func TestDialTCPAvoidingP2PDialsLANIPv4AndSkipsP2P(t *testing.T) {
	origLookup := lookupDialIPAddr
	origDial := dialTCPContext
	origStagger := dialStaggerDelay
	t.Cleanup(func() {
		lookupDialIPAddr = origLookup
		dialTCPContext = origDial
		dialStaggerDelay = origStagger
	})

	dialStaggerDelay = 25 * time.Millisecond
	lookupDialIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
		if host != "Zengs-MacBook-Pro.local" {
			t.Fatalf("unexpected lookup host %q", host)
		}
		return []net.IPAddr{
			{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
			{IP: net.ParseIP("fe80::2"), Zone: "llw0"},
			{IP: net.ParseIP("fe80::3"), Zone: "en0"},
			{IP: net.ParseIP("2001:db8::5")},
			{IP: net.ParseIP("192.168.173.208")},
		}, nil
	}

	var (
		mu     sync.Mutex
		dialed []string
	)
	dialTCPContext = func(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
		mu.Lock()
		dialed = append(dialed, address)
		mu.Unlock()
		c1, c2 := net.Pipe()
		_ = c2.Close()
		return c1, nil
	}

	conn, err := dialTCPAvoidingP2P(context.Background(), &net.Dialer{}, "Zengs-MacBook-Pro.local:5900")
	if err != nil {
		t.Fatalf("dialTCPAvoidingP2P returned err: %v", err)
	}
	_ = conn.Close()

	mu.Lock()
	gotDialed := slices.Clone(dialed)
	mu.Unlock()

	if len(gotDialed) != 1 || gotDialed[0] != "192.168.173.208:5900" {
		t.Fatalf("dialed = %v, want [192.168.173.208:5900]", gotDialed)
	}
}

func TestDialTCPAvoidingP2PStaggerFallsBackToEn0AndPreservesZone(t *testing.T) {
	origLookup := lookupDialIPAddr
	origDial := dialTCPContext
	origStagger := dialStaggerDelay
	t.Cleanup(func() {
		lookupDialIPAddr = origLookup
		dialTCPContext = origDial
		dialStaggerDelay = origStagger
	})

	dialStaggerDelay = 20 * time.Millisecond
	lookupDialIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
		return []net.IPAddr{
			{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
			{IP: net.ParseIP("fe80::3"), Zone: "en0"},
			{IP: net.ParseIP("192.168.173.208")},
		}, nil
	}

	var (
		mu      sync.Mutex
		dialed  []string
		winnerC net.Conn
	)
	dialTCPContext = func(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
		mu.Lock()
		dialed = append(dialed, address)
		mu.Unlock()
		switch address {
		case "192.168.173.208:5900":
			<-ctx.Done()
			return nil, ctx.Err()
		case "[fe80::3%en0]:5900":
			c1, c2 := net.Pipe()
			_ = c2.Close()
			mu.Lock()
			winnerC = c1
			mu.Unlock()
			return c1, nil
		default:
			return nil, errors.New("unexpected target: " + address)
		}
	}

	conn, err := dialTCPAvoidingP2P(context.Background(), &net.Dialer{}, "mac.local:5900")
	if err != nil {
		t.Fatalf("dialTCPAvoidingP2P returned err: %v", err)
	}
	defer conn.Close()

	mu.Lock()
	gotDialed := slices.Clone(dialed)
	gotWinner := winnerC
	mu.Unlock()

	if conn != gotWinner {
		t.Fatalf("expected winning conn from [fe80::3%%en0]:5900")
	}
	wantDialed := []string{"192.168.173.208:5900", "[fe80::3%en0]:5900"}
	if !slices.Equal(gotDialed, wantDialed) {
		t.Fatalf("dialed = %v, want %v", gotDialed, wantDialed)
	}
}

func TestDialTCPAvoidingP2PLiteralAndFallbacks(t *testing.T) {
	origLookup := lookupDialIPAddr
	origDial := dialTCPContext
	t.Cleanup(func() {
		lookupDialIPAddr = origLookup
		dialTCPContext = origDial
	})

	t.Run("explicit IP literal skips lookup", func(t *testing.T) {
		lookupCalled := false
		lookupDialIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			lookupCalled = true
			return nil, errors.New("must not be called")
		}
		var gotTarget string
		dialTCPContext = func(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
			gotTarget = address
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		}

		for _, addr := range []string{"192.168.1.10:5900", "[fe80::1%en0]:5900"} {
			conn, err := dialTCPAvoidingP2P(context.Background(), &net.Dialer{}, addr)
			if err != nil {
				t.Fatalf("dialTCPAvoidingP2P(%q) err: %v", addr, err)
			}
			_ = conn.Close()
			if gotTarget != addr {
				t.Fatalf("dialed %q, want %q", gotTarget, addr)
			}
		}
		if lookupCalled {
			t.Fatal("expected lookupDialIPAddr not to be called for IP literals")
		}
	})

	t.Run("lookup error falls back to original address", func(t *testing.T) {
		lookupDialIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return nil, errors.New("dns failure")
		}
		var gotTarget string
		dialTCPContext = func(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
			gotTarget = address
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		}

		conn, err := dialTCPAvoidingP2P(context.Background(), &net.Dialer{}, "fallback.local:5900")
		if err != nil {
			t.Fatalf("dialTCPAvoidingP2P err: %v", err)
		}
		_ = conn.Close()
		if gotTarget != "fallback.local:5900" {
			t.Fatalf("dialed %q, want fallback.local:5900", gotTarget)
		}
	})

	t.Run("only P2P addrs falls back to original address", func(t *testing.T) {
		lookupDialIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
			return []net.IPAddr{
				{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
				{IP: net.ParseIP("fe80::2"), Zone: "llw0"},
			}, nil
		}
		var gotTarget string
		dialTCPContext = func(ctx context.Context, dialer *net.Dialer, address string) (net.Conn, error) {
			gotTarget = address
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		}

		conn, err := dialTCPAvoidingP2P(context.Background(), &net.Dialer{}, "p2p-only.local:5900")
		if err != nil {
			t.Fatalf("dialTCPAvoidingP2P err: %v", err)
		}
		_ = conn.Close()
		if gotTarget != "p2p-only.local:5900" {
			t.Fatalf("dialed %q, want p2p-only.local:5900", gotTarget)
		}
	})
}

func TestDialTCPAvoidingP2PRealLoopback(t *testing.T) {
	origLookup := lookupDialIPAddr
	t.Cleanup(func() {
		lookupDialIPAddr = origLookup
	})

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	accepted := make(chan struct{})
	go func() {
		conn, err := ln.Accept()
		if err == nil {
			_ = conn.Close()
		}
		close(accepted)
	}()

	_, port, err := net.SplitHostPort(ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}

	lookupDialIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
		return []net.IPAddr{
			{IP: net.ParseIP("fe80::1"), Zone: "awdl0"},
			{IP: net.ParseIP("fe80::2"), Zone: "llw0"},
			{IP: net.ParseIP("127.0.0.1")},
		}, nil
	}

	conn, err := dialTCPAvoidingP2P(context.Background(), &net.Dialer{Timeout: time.Second}, net.JoinHostPort("test-mac.local", port))
	if err != nil {
		t.Fatalf("dialTCPAvoidingP2P real loopback err: %v", err)
	}
	defer conn.Close()

	if _, ok := conn.(*net.TCPConn); !ok {
		t.Fatalf("expected *net.TCPConn, got %T", conn)
	}
	<-accepted
}
