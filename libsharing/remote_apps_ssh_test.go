package libsharing

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestValidateRemoteAppBundleID(t *testing.T) {
	valid := []string{
		"com.apple.Safari",
		"com.apple.finder",
		"com.t3tools.t3code",
		"org.mozilla.firefox-beta",
		"dev.zed.Zed_Preview+1",
		"A1.B2_C3-D4+E5",
	}
	for _, bid := range valid {
		if err := validateRemoteAppBundleID(bid); err != nil {
			t.Fatalf("expected valid bundleID %q, got error: %v", bid, err)
		}
	}

	invalid := []string{
		"",
		"-a",
		"-b",
		"com.apple.Safari; rm -rf /",
		"com.apple.Safari' && id '",
		"com.apple.Safari\"$(whoami)\"",
		"com.apple.Safari`id`",
		"com.apple.Safari | cat /etc/passwd",
		"com.apple.Safari\nid",
		"com.apple.Safari/../../bin/sh",
		"com.apple.Safari with spaces",
		strings.Repeat("a", remoteAppsMaxBundleIDLength+1),
	}
	for _, bid := range invalid {
		if err := validateRemoteAppBundleID(bid); err == nil {
			t.Fatalf("expected rejection for unsafe bundleID %q, got nil error", bid)
		}
	}
}

func TestRemoteAppsJXAScriptsContainNoSingleQuotes(t *testing.T) {
	if strings.Contains(listRemoteAppsJXAScript, "'") {
		t.Fatal("listRemoteAppsJXAScript must not contain single quotes so -e '...' is shell-safe")
	}
	if strings.Contains(fetchRemoteAppIconsJXAScript, "'") {
		t.Fatal("fetchRemoteAppIconsJXAScript must not contain single quotes so -e '...' is shell-safe")
	}
	if strings.Contains(queryFocusedInputJXAScript, "'") {
		t.Fatal("queryFocusedInputJXAScript must not contain single quotes so -e '...' is shell-safe")
	}
}

func TestParseFocusedInputJSON(t *testing.T) {
	t.Run("untrusted", func(t *testing.T) {
		got, err := parseFocusedInputJSON([]byte(`{"trusted":false,"editable":true,"secure":true,"frontmostBundleID":" com.apple.Safari "}`))
		if err != nil {
			t.Fatalf("parseFocusedInputJSON failed: %v", err)
		}
		if got.Trusted || got.Editable || got.Secure || got.FrontmostBundleID != "com.apple.Safari" {
			t.Fatalf("unexpected untrusted payload: %+v", got)
		}
	})

	t.Run("trusted read-only", func(t *testing.T) {
		got, err := parseFocusedInputJSON([]byte(`  {"trusted":true,"editable":false,"secure":false,"frontmostBundleID":"com.apple.Preview"}  `))
		if err != nil {
			t.Fatalf("parseFocusedInputJSON failed: %v", err)
		}
		if !got.Trusted || got.Editable || got.Secure || got.FrontmostBundleID != "com.apple.Preview" {
			t.Fatalf("unexpected read-only payload: %+v", got)
		}
	})

	t.Run("trusted editable and secure", func(t *testing.T) {
		got, err := parseFocusedInputJSON([]byte(`noise {"trusted":true,"editable":true,"secure":true,"frontmostBundleID":"com.apple.Safari"} trailing`))
		if err != nil {
			t.Fatalf("parseFocusedInputJSON failed: %v", err)
		}
		if !got.Trusted || !got.Editable || !got.Secure || got.FrontmostBundleID != "com.apple.Safari" {
			t.Fatalf("unexpected secure payload: %+v", got)
		}
	})

	t.Run("invalid JSON", func(t *testing.T) {
		if _, err := parseFocusedInputJSON([]byte("not json")); err == nil {
			t.Fatal("expected error for invalid focused input JSON")
		}
	})
}

func TestParseRemoteAppsJSON(t *testing.T) {
	raw := []byte(`
		[{"bundleID":"com.apple.Safari","name":"Safari","active":false,"bundlePath":"/Applications/Safari.app"},
		 {"bundleID":"com.apple.Safari","name":"Safari","active":true,"bundlePath":""},
		 {"bundleID":"","name":"NoID","active":false,"bundlePath":"/Applications/Bad.app"},
		 {"bundleID":"com.apple.Terminal","name":"","active":false,"bundlePath":"/System/Applications/Utilities/Terminal.app"}]
	`)
	apps, err := parseRemoteAppsJSON(raw)
	if err != nil {
		t.Fatalf("parseRemoteAppsJSON failed: %v", err)
	}
	if len(apps) != 2 {
		t.Fatalf("expected 2 deduplicated apps, got %d: %+v", len(apps), apps)
	}
	if apps[0].BundleID != "com.apple.Safari" || !apps[0].Active || apps[0].BundlePath != "/Applications/Safari.app" {
		t.Fatalf("unexpected merged Safari entry: %+v", apps[0])
	}
	if apps[1].BundleID != "com.apple.Terminal" || apps[1].Name != "com.apple.Terminal" {
		t.Fatalf("expected empty name fallback to bundleID, got %+v", apps[1])
	}

	if _, err := parseRemoteAppsJSON([]byte("not json")); err == nil {
		t.Fatal("expected error for invalid JSON")
	}
}

func TestParseAndChunkRemoteAppIconRequests(t *testing.T) {
	input := `[
		{"bundleID":"com.apple.Safari","bundlePath":"/Applications/Safari.app"},
		{"bundleID":"com.apple.Safari","bundlePath":"/Applications/Safari.app"},
		{"bundleID":"bad;rm -rf /","bundlePath":"/Applications/Evil.app"},
		{"bundleID":"com.apple.NoPath","bundlePath":""},
		{"bundleID":"com.apple.Nul","bundlePath":"/Applications/A\u0000B.app"},
		{"bundleID":"com.apple.Terminal","bundlePath":"/System/Applications/Utilities/Terminal.app"}
	]`
	reqs, err := parseRemoteAppIconRequests(input)
	if err != nil {
		t.Fatalf("parseRemoteAppIconRequests failed: %v", err)
	}
	if len(reqs) != 2 {
		t.Fatalf("expected 2 valid unique requests, got %d: %+v", len(reqs), reqs)
	}
	if reqs[0].BundleID != "com.apple.Safari" || reqs[1].BundleID != "com.apple.Terminal" {
		t.Fatalf("unexpected filtered requests: %+v", reqs)
	}

	// Build 35 requests and verify chunking at batch size 16 -> [16, 16, 3].
	many := make([]remoteSSHAppIconRequest, 35)
	for i := range many {
		many[i] = remoteSSHAppIconRequest{
			BundleID:   fmt.Sprintf("com.example.App%d", i),
			BundlePath: fmt.Sprintf("/Applications/App%d.app", i),
		}
	}
	chunks := chunkRemoteAppIconRequests(many, remoteAppsSSHIconBatchSize)
	if len(chunks) != 3 {
		t.Fatalf("expected 3 chunks for 35 items, got %d", len(chunks))
	}
	if len(chunks[0]) != 16 || len(chunks[1]) != 16 || len(chunks[2]) != 3 {
		t.Fatalf("unexpected chunk lengths: %d, %d, %d", len(chunks[0]), len(chunks[1]), len(chunks[2]))
	}
}

func TestVerifySSHHostKey(t *testing.T) {
	_, privA, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	_, privB, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signerA, err := ssh.NewSignerFromKey(privA)
	if err != nil {
		t.Fatal(err)
	}
	signerB, err := ssh.NewSignerFromKey(privB)
	if err != nil {
		t.Fatal(err)
	}
	fpA := ssh.FingerprintSHA256(signerA.PublicKey())
	fpB := ssh.FingerprintSHA256(signerB.PublicKey())
	if !strings.HasPrefix(fpA, "SHA256:") || fpA == fpB {
		t.Fatalf("unexpected fingerprints: A=%q B=%q", fpA, fpB)
	}

	// TOFU: empty trusted key accepts any observed fingerprint.
	if err := verifySSHHostKey(fpA, ""); err != nil {
		t.Fatalf("TOFU should accept when trustedHostKey is empty, got: %v", err)
	}
	// Exact match succeeds.
	if err := verifySSHHostKey(fpA, fpA); err != nil {
		t.Fatalf("matching host key should succeed, got: %v", err)
	}
	// Mismatch fails with clear error.
	err = verifySSHHostKey(fpB, fpA)
	if err == nil || !strings.Contains(err.Error(), "SSH host key mismatch") {
		t.Fatalf("expected SSH host key mismatch error, got: %v", err)
	}
}

type fakeSSHCloser struct {
	closed atomic.Int32
}

func (f *fakeSSHCloser) Close() error {
	f.closed.Add(1)
	return nil
}

func TestRemoteAppsSSHClientPoolReuseEvictionAndCleanup(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	pool := newRemoteAppsSSHClientPool(60*time.Second, 2, func() time.Time { return now })
	passHash := sha256.Sum256([]byte("secret"))

	c1 := &fakeSSHCloser{}
	e1 := pool.putAndAcquire("100.64.0.1:22", "alice", passHash, "SHA256:hostA", nil, c1)
	pool.release(e1, false)

	// Re-acquire using TOFU (empty trustedHostKey) hits the pooled entry.
	hitTofu := pool.acquireExisting("100.64.0.1:22", "alice", passHash, "")
	if hitTofu != e1 {
		t.Fatal("expected TOFU lookup to reuse existing pooled entry")
	}
	pool.release(hitTofu, false)

	// Re-acquire using observed pinned host key hits the exact same entry.
	hitPinned := pool.acquireExisting("100.64.0.1:22", "alice", passHash, "SHA256:hostA")
	if hitPinned != e1 {
		t.Fatal("expected pinned lookup to reuse existing pooled entry")
	}
	pool.release(hitPinned, false)

	// Different trustedHostKey misses the pool (forcing a fresh handshake that checks host key).
	if miss := pool.acquireExisting("100.64.0.1:22", "alice", passHash, "SHA256:different"); miss != nil {
		t.Fatal("expected pool miss when trustedHostKey differs")
	}

	// Fill past maxSize=2 -> oldest idle entry (c1) is evicted and closed.
	now = now.Add(5 * time.Second)
	c2 := &fakeSSHCloser{}
	e2 := pool.putAndAcquire("100.64.0.2:22", "alice", passHash, "SHA256:hostB", nil, c2)
	pool.release(e2, false)

	now = now.Add(5 * time.Second)
	c3 := &fakeSSHCloser{}
	e3 := pool.putAndAcquire("100.64.0.3:22", "alice", passHash, "SHA256:hostC", nil, c3)
	pool.release(e3, false)

	if c1.closed.Load() != 1 {
		t.Fatalf("expected LRU entry c1 to be closed once, got %d", c1.closed.Load())
	}
	if pool.size() != 2 {
		t.Fatalf("expected pool size 2, got %d", pool.size())
	}

	// Advance past 60s idle TTL -> idle entries expire and close.
	now = now.Add(61 * time.Second)
	evicted := pool.evictExpired()
	if evicted != 2 {
		t.Fatalf("expected 2 expired entries evicted, got %d", evicted)
	}
	if c2.closed.Load() != 1 || c3.closed.Load() != 1 {
		t.Fatalf("expected c2 and c3 closed once, got c2=%d c3=%d", c2.closed.Load(), c3.closed.Load())
	}
	if pool.size() != 0 {
		t.Fatalf("expected empty pool after expiry, got %d", pool.size())
	}

	// Broken release closes and evicts entry immediately.
	c4 := &fakeSSHCloser{}
	e4 := pool.putAndAcquire("100.64.0.4:22", "alice", passHash, "SHA256:hostD", nil, c4)
	pool.release(e4, true)
	if c4.closed.Load() != 1 || pool.size() != 0 {
		t.Fatalf("expected broken entry closed and evicted, closed=%d size=%d", c4.closed.Load(), pool.size())
	}
}

func startMockSSHServer(
	t *testing.T,
	wantUser string,
	wantPass string,
	keyboardInteractiveOnly bool,
	onExec func(cmd string, stdin []byte) (stdout string, exitStatus uint32),
) (host string, port int32, hostKeyFP string, connCount *atomic.Int32, closeActive func()) {
	t.Helper()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	hostKeyFP = ssh.FingerprintSHA256(signer.PublicKey())

	cfg := &ssh.ServerConfig{}
	if keyboardInteractiveOnly {
		cfg.KeyboardInteractiveCallback = func(conn ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			if conn.User() != wantUser {
				return nil, fmt.Errorf("bad user")
			}
			answers, err := client(conn.User(), "", []string{"Password:"}, []bool{false})
			if err != nil || len(answers) != 1 || answers[0] != wantPass {
				return nil, fmt.Errorf("bad password")
			}
			return &ssh.Permissions{}, nil
		}
	} else {
		cfg.PasswordCallback = func(conn ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if conn.User() == wantUser && string(password) == wantPass {
				return &ssh.Permissions{}, nil
			}
			return nil, fmt.Errorf("bad credentials")
		}
	}
	cfg.AddHostKey(signer)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var activeConns []net.Conn
	connCount = &atomic.Int32{}

	closeActive = func() {
		mu.Lock()
		conns := append([]net.Conn(nil), activeConns...)
		activeConns = nil
		mu.Unlock()
		for _, c := range conns {
			_ = c.Close()
		}
	}

	t.Cleanup(func() {
		_ = ln.Close()
		closeActive()
	})

	go func() {
		for {
			rawConn, err := ln.Accept()
			if err != nil {
				return
			}
			connCount.Add(1)
			mu.Lock()
			activeConns = append(activeConns, rawConn)
			mu.Unlock()

			go func(c net.Conn) {
				defer c.Close()
				sshConn, chans, reqs, err := ssh.NewServerConn(c, cfg)
				if err != nil {
					return
				}
				defer sshConn.Close()
				go ssh.DiscardRequests(reqs)
				for newChan := range chans {
					if newChan.ChannelType() != "session" {
						_ = newChan.Reject(ssh.UnknownChannelType, "unsupported")
						continue
					}
					ch, chReqs, err := newChan.Accept()
					if err != nil {
						continue
					}
					go func(ch ssh.Channel, chReqs <-chan *ssh.Request) {
						defer ch.Close()
						for req := range chReqs {
							if req.Type != "exec" {
								if req.WantReply {
									_ = req.Reply(false, nil)
								}
								continue
							}
							if len(req.Payload) < 4 {
								_ = req.Reply(false, nil)
								return
							}
							cmdLen := binary.BigEndian.Uint32(req.Payload[:4])
							if int(4+cmdLen) > len(req.Payload) {
								_ = req.Reply(false, nil)
								return
							}
							cmd := string(req.Payload[4 : 4+cmdLen])
							_ = req.Reply(true, nil)

							var stdinBytes []byte
							if strings.Contains(cmd, "fileHandleWithStandardInput") {
								stdinBytes, _ = io.ReadAll(ch)
							}
							out, status := onExec(cmd, stdinBytes)
							if out != "" {
								_, _ = io.WriteString(ch, out)
							}
							var statusPayload [4]byte
							binary.BigEndian.PutUint32(statusPayload[:], status)
							_, _ = ch.SendRequest("exit-status", false, statusPayload[:])
							return
						}
					}(ch, chReqs)
				}
			}(rawConn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	return addr.IP.String(), int32(addr.Port), hostKeyFP, connCount, closeActive
}

func TestRemoteAppsSSHLoopbackPoolTOFUAndReconnect(t *testing.T) {
	defaultRemoteAppsSSHPool.closeAll()
	t.Cleanup(func() { defaultRemoteAppsSSHPool.closeAll() })

	var lastActivated atomic.Value
	host, port, wantFP, connCount, closeActive := startMockSSHServer(
		t,
		"zeng",
		"hunter2",
		true, // Verify macOS PAM keyboard-interactive auth path!
		func(cmd string, stdin []byte) (string, uint32) {
			switch {
			case strings.Contains(cmd, "runningApplications"):
				return `[{"bundleID":"com.apple.Safari","name":"Safari","active":true,"bundlePath":"/Applications/Safari.app"}]`, 0
			case strings.Contains(cmd, "iconForFile"):
				if !strings.Contains(string(stdin), "com.apple.Safari") {
					return "{}", 0
				}
				return `{"com.apple.Safari":"aVZCT1J3MEtHZ28="}`, 0
			case strings.HasPrefix(cmd, "/usr/bin/open -b "):
				lastActivated.Store(cmd)
				return "", 0
			default:
				return "", 1
			}
		},
	)

	// 1. TOFU ListRemoteAppsSSH observes host key and returns apps.
	res, err := ListRemoteAppsSSH(context.Background(), host, port, "zeng", "hunter2", "")
	if err != nil {
		t.Fatalf("ListRemoteAppsSSH failed: %v", err)
	}
	if res.HostKeyFingerprint != wantFP {
		t.Fatalf("expected TOFU fingerprint %q, got %q", wantFP, res.HostKeyFingerprint)
	}
	if !strings.Contains(res.AppsJSON, "com.apple.Safari") {
		t.Fatalf("unexpected AppsJSON: %s", res.AppsJSON)
	}

	// 2. FetchRemoteAppIconsSSH with pinned host key reuses the SAME SSH connection.
	iconsJSON, err := FetchRemoteAppIconsSSH(
		context.Background(),
		host,
		port,
		"zeng",
		"hunter2",
		wantFP,
		`[{"bundleID":"com.apple.Safari","bundlePath":"/Applications/Safari.app"}]`,
	)
	if err != nil {
		t.Fatalf("FetchRemoteAppIconsSSH failed: %v", err)
	}
	if !strings.Contains(iconsJSON, "aVZCT1J3MEtHZ28=") {
		t.Fatalf("unexpected iconsJSON: %s", iconsJSON)
	}

	// 3. ActivateRemoteAppSSH reuses the SAME SSH connection.
	if err := ActivateRemoteAppSSH(context.Background(), host, port, "zeng", "hunter2", wantFP, "com.apple.Safari"); err != nil {
		t.Fatalf("ActivateRemoteAppSSH failed: %v", err)
	}
	if got, _ := lastActivated.Load().(string); got != "/usr/bin/open -b 'com.apple.Safari'" {
		t.Fatalf("unexpected activate command: %q", got)
	}
	if dials := connCount.Load(); dials != 1 {
		t.Fatalf("expected 1 pooled SSH connection across list+icons+activate, got %d dials", dials)
	}

	// 4. Stale/dropped pooled connection automatically reconnects once and succeeds.
	closeActive()
	time.Sleep(15 * time.Millisecond)
	if err := ActivateRemoteAppSSH(context.Background(), host, port, "zeng", "hunter2", wantFP, "com.apple.Safari"); err != nil {
		t.Fatalf("expected automatic reconnect on stale connection, got: %v", err)
	}
	if dials := connCount.Load(); dials != 2 {
		t.Fatalf("expected 2 total dials after stale reconnect, got %d", dials)
	}

	// 5. Mismatched trustedHostKey is rejected cleanly.
	_, err = ListRemoteAppsSSH(context.Background(), host, port, "zeng", "hunter2", "SHA256:wrongfingerprint")
	if err == nil || !strings.Contains(err.Error(), "SSH host key mismatch") {
		t.Fatalf("expected SSH host key mismatch error, got: %v", err)
	}
}

func TestQueryFocusedInputSSHLoopback(t *testing.T) {
	defaultRemoteAppsSSHPool.closeAll()
	t.Cleanup(func() { defaultRemoteAppsSSHPool.closeAll() })

	var response atomic.Value
	response.Store(`{"trusted":false,"editable":false,"secure":false,"frontmostBundleID":"com.apple.Safari"}`)

	host, port, wantFP, connCount, _ := startMockSSHServer(
		t,
		"zeng",
		"hunter2",
		true,
		func(cmd string, _ []byte) (string, uint32) {
			switch {
			case strings.Contains(cmd, "AXIsProcessTrusted"):
				out, _ := response.Load().(string)
				return out, 0
			case strings.Contains(cmd, "runningApplications"):
				return `[{"bundleID":"com.apple.Safari","name":"Safari","active":true,"bundlePath":"/Applications/Safari.app"}]`, 0
			default:
				return "", 1
			}
		},
	)

	// 1. TOFU query with trusted=false.
	res, err := QueryFocusedInputSSH(context.Background(), host, port, "zeng", "hunter2", "")
	if err != nil {
		t.Fatalf("QueryFocusedInputSSH untrusted failed: %v", err)
	}
	if res.HostKeyFingerprint != wantFP || res.Trusted || res.Editable || res.Secure || res.FrontmostBundleID != "com.apple.Safari" {
		t.Fatalf("unexpected untrusted result: %+v", res)
	}

	// 2. Trusted read-only element reuses pooled connection.
	response.Store(`{"trusted":true,"editable":false,"secure":false,"frontmostBundleID":"com.apple.Safari"}`)
	res, err = QueryFocusedInputSSH(context.Background(), host, port, "zeng", "hunter2", wantFP)
	if err != nil {
		t.Fatalf("QueryFocusedInputSSH read-only failed: %v", err)
	}
	if !res.Trusted || res.Editable || res.Secure || res.FrontmostBundleID != "com.apple.Safari" {
		t.Fatalf("unexpected read-only result: %+v", res)
	}

	// 3. Trusted editable + secure element reuses pooled connection.
	response.Store(`{"trusted":true,"editable":true,"secure":true,"frontmostBundleID":"com.apple.Terminal"}`)
	res, err = QueryFocusedInputSSH(context.Background(), host, port, "zeng", "hunter2", wantFP)
	if err != nil {
		t.Fatalf("QueryFocusedInputSSH editable+secure failed: %v", err)
	}
	if !res.Trusted || !res.Editable || !res.Secure || res.FrontmostBundleID != "com.apple.Terminal" {
		t.Fatalf("unexpected editable+secure result: %+v", res)
	}

	// 4. ListRemoteAppsSSH shares the exact same pooled SSH connection.
	if _, err := ListRemoteAppsSSH(context.Background(), host, port, "zeng", "hunter2", wantFP); err != nil {
		t.Fatalf("ListRemoteAppsSSH failed: %v", err)
	}
	if dials := connCount.Load(); dials != 1 {
		t.Fatalf("expected 1 pooled SSH connection across QueryFocusedInputSSH + ListRemoteAppsSSH, got %d", dials)
	}

	// 5. Mismatched host key is rejected.
	if _, err := QueryFocusedInputSSH(context.Background(), host, port, "zeng", "hunter2", "SHA256:bad"); err == nil || !strings.Contains(err.Error(), "SSH host key mismatch") {
		t.Fatalf("expected SSH host key mismatch error, got: %v", err)
	}
}

func startHangingNewSessionSSHServer(t *testing.T, hangAfterChannels int32) (host string, port int32, hostKeyFP string, connCount *atomic.Int32) {
	t.Helper()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	hostKeyFP = ssh.FingerprintSHA256(signer.PublicKey())

	cfg := &ssh.ServerConfig{
		PasswordCallback: func(conn ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if conn.User() == "zeng" && string(password) == "hunter2" {
				return &ssh.Permissions{}, nil
			}
			return nil, fmt.Errorf("bad credentials")
		},
	}
	cfg.AddHostKey(signer)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	connCount = &atomic.Int32{}
	stopCh := make(chan struct{})
	var mu sync.Mutex
	var conns []net.Conn
	t.Cleanup(func() {
		close(stopCh)
		_ = ln.Close()
		mu.Lock()
		for _, c := range conns {
			_ = c.Close()
		}
		mu.Unlock()
	})

	go func() {
		for {
			rawConn, err := ln.Accept()
			if err != nil {
				return
			}
			dialNum := connCount.Add(1)
			mu.Lock()
			conns = append(conns, rawConn)
			mu.Unlock()

			go func(c net.Conn, connIndex int32) {
				defer c.Close()
				sshConn, chans, reqs, err := ssh.NewServerConn(c, cfg)
				if err != nil {
					return
				}
				defer sshConn.Close()
				go ssh.DiscardRequests(reqs)
				var chanNum int32
				for newChan := range chans {
					chanNum++
					if connIndex == 1 && chanNum > hangAfterChannels {
						// Simulate half-open TCP link: never accept or reject the channel open.
						select {
						case <-stopCh:
						case <-time.After(5 * time.Second):
						}
						return
					}
					ch, chReqs, err := newChan.Accept()
					if err != nil {
						continue
					}
					go func(ch ssh.Channel, chReqs <-chan *ssh.Request) {
						defer ch.Close()
						for req := range chReqs {
							if req.Type != "exec" {
								if req.WantReply {
									_ = req.Reply(false, nil)
								}
								continue
							}
							_ = req.Reply(true, nil)
							_, _ = io.WriteString(ch, "ok")
							var statusPayload [4]byte
							binary.BigEndian.PutUint32(statusPayload[:], 0)
							_, _ = ch.SendRequest("exit-status", false, statusPayload[:])
							return
						}
					}(ch, chReqs)
				}
			}(rawConn, dialNum)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	return addr.IP.String(), int32(addr.Port), hostKeyFP, connCount
}

func TestExecSSHCommandHalfOpenNewSessionTimeout(t *testing.T) {
	// P0-2: context.AfterFunc registered before client.NewSession() must abort a hung
	// half-open NewSession() within the command timeout (~80ms) and mark client closed.
	host, port, fp, connCount := startHangingNewSessionSSHServer(t, 1)
	pool := newRemoteAppsSSHClientPool(60*time.Second, 4, time.Now)
	t.Cleanup(pool.closeAll)

	// 1. First command populates the pool on connection #1.
	out, gotFP, err := runRemoteAppsSSHCommandWithTimeout(
		context.Background(), pool, host, port, "zeng", "hunter2", fp, "echo warm", nil, time.Second,
	)
	if err != nil || string(out) != "ok" || gotFP != fp {
		t.Fatalf("warmup failed: out=%q fp=%q err=%v", out, gotFP, err)
	}
	if connCount.Load() != 1 {
		t.Fatalf("expected 1 dial after warmup, got %d", connCount.Load())
	}

	// 2. Direct execSSHCommandWithClientState on the pooled client whose 2nd NewSession hangs.
	passHash := sha256.Sum256([]byte("hunter2"))
	entry := pool.acquireExisting(net.JoinHostPort(host, fmt.Sprintf("%d", port)), "zeng", passHash, fp)
	if entry == nil {
		t.Fatal("expected pooled entry")
	}
	start := time.Now()
	_, _, transportErr, _, clientClosed := execSSHCommandWithClientState(
		context.Background(), entry.client, "echo hung", nil, 80*time.Millisecond,
	)
	elapsed := time.Since(start)
	pool.release(entry, true)
	if !errors.Is(transportErr, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded on hung NewSession, got %v", transportErr)
	}
	if !clientClosed {
		t.Fatal("expected hung NewSession timeout to force-close underlying ssh.Client")
	}
	if elapsed > 600*time.Millisecond {
		t.Fatalf("hung NewSession took too long to abort: %v", elapsed)
	}

	// 3. End-to-end pool retry: fresh server hangs on conn #1's 2nd channel, conn #2 succeeds.
	host2, port2, fp2, connCount2 := startHangingNewSessionSSHServer(t, 1)
	pool2 := newRemoteAppsSSHClientPool(60*time.Second, 4, time.Now)
	t.Cleanup(pool2.closeAll)

	if _, _, err := runRemoteAppsSSHCommandWithTimeout(
		context.Background(), pool2, host2, port2, "zeng", "hunter2", fp2, "echo warm", nil, time.Second,
	); err != nil {
		t.Fatalf("warmup2 failed: %v", err)
	}

	start = time.Now()
	out, _, err = runRemoteAppsSSHCommandWithTimeout(
		context.Background(), pool2, host2, port2, "zeng", "hunter2", fp2, "echo retry", nil, 80*time.Millisecond,
	)
	elapsed = time.Since(start)
	if err != nil || string(out) != "ok" {
		t.Fatalf("expected transparent reconnect after hung NewSession timeout, got out=%q err=%v", out, err)
	}
	if connCount2.Load() != 2 {
		t.Fatalf("expected 2 dials after evicting half-open connection, got %d", connCount2.Load())
	}
	if elapsed > 1*time.Second {
		t.Fatalf("reconnect after hung NewSession took too long: %v", elapsed)
	}
}

func TestRemoteAppsSSHConcurrentCancelDoesNotKillSibling(t *testing.T) {
	// P1-1: Cancelling request A on a shared pooled *ssh.Client closes only A's session
	// channel, does not kill sibling request B, and preserves the healthy pooled connection.
	pool := newRemoteAppsSSHClientPool(60*time.Second, 4, time.Now)
	t.Cleanup(pool.closeAll)

	aStarted := make(chan struct{}, 1)
	bStarted := make(chan struct{}, 1)
	releaseA := make(chan struct{})
	releaseB := make(chan struct{})
	t.Cleanup(func() {
		select {
		case <-releaseA:
		default:
			close(releaseA)
		}
		select {
		case <-releaseB:
		default:
			close(releaseB)
		}
	})

	host, port, wantFP, connCount, _ := startMockSSHServer(
		t,
		"zeng",
		"hunter2",
		false,
		func(cmd string, _ []byte) (string, uint32) {
			switch cmd {
			case "warm":
				return "warm-ok", 0
			case "slow-a":
				aStarted <- struct{}{}
				<-releaseA
				return "a-done", 0
			case "slow-b":
				bStarted <- struct{}{}
				<-releaseB
				return "b-ok", 0
			case "after":
				return "after-ok", 0
			default:
				return "", 1
			}
		},
	)

	// Warm up pool so A and B share a single pooled *ssh.Client.
	out, fp, err := runRemoteAppsSSHCommandWithTimeout(
		context.Background(), pool, host, port, "zeng", "hunter2", "", "warm", nil, 2*time.Second,
	)
	if err != nil || string(out) != "warm-ok" || fp != wantFP {
		t.Fatalf("warmup failed: out=%q fp=%q err=%v", out, fp, err)
	}
	if connCount.Load() != 1 {
		t.Fatalf("expected 1 dial after warmup, got %d", connCount.Load())
	}

	ctxA, cancelA := context.WithCancel(context.Background())
	defer cancelA()

	errACh := make(chan error, 1)
	type bResult struct {
		out string
		err error
	}
	resBCh := make(chan bResult, 1)

	go func() {
		_, _, err := runRemoteAppsSSHCommandWithTimeout(
			ctxA, pool, host, port, "zeng", "hunter2", wantFP, "slow-a", nil, 5*time.Second,
		)
		errACh <- err
	}()
	go func() {
		out, _, err := runRemoteAppsSSHCommandWithTimeout(
			context.Background(), pool, host, port, "zeng", "hunter2", wantFP, "slow-b", nil, 5*time.Second,
		)
		resBCh <- bResult{out: string(out), err: err}
	}()

	select {
	case <-aStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for slow-a to start")
	}
	select {
	case <-bStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for slow-b to start")
	}
	if connCount.Load() != 1 {
		t.Fatalf("expected A and B to share 1 SSH connection, got %d dials", connCount.Load())
	}

	// Cancel A while B is still in flight.
	cancelA()

	select {
	case errA := <-errACh:
		if !errors.Is(errA, context.Canceled) {
			t.Fatalf("expected request A to fail with context.Canceled, got %v", errA)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for canceled request A to exit")
	}

	// Release B: it must complete cleanly on the same surviving SSH connection.
	close(releaseB)
	select {
	case resB := <-resBCh:
		if resB.err != nil || resB.out != "b-ok" {
			t.Fatalf("expected sibling request B to succeed after A canceled, got out=%q err=%v", resB.out, resB.err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for sibling request B")
	}

	// Subsequent request must still reuse the exact same healthy pooled connection.
	out, _, err = runRemoteAppsSSHCommandWithTimeout(
		context.Background(), pool, host, port, "zeng", "hunter2", wantFP, "after", nil, 2*time.Second,
	)
	if err != nil || string(out) != "after-ok" {
		t.Fatalf("post-cancel pooled request failed: out=%q err=%v", out, err)
	}
	if connCount.Load() != 1 {
		t.Fatalf("expected healthy SSH connection to remain pooled (1 dial total), got %d dials", connCount.Load())
	}
	if pool.size() != 1 {
		t.Fatalf("expected pool size 1, got %d", pool.size())
	}
}
