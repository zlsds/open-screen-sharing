package rfb

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"maps"
	"net"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

func TestForcedSilenceReconfigureClearsStaleHeldDisplay(t *testing.T) {
	clientConn, serverConn := net.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	written := make(chan []byte, 8)
	go func() {
		defer serverConn.Close()
		buf := make([]byte, 4096)
		for {
			n, err := serverConn.Read(buf)
			if err != nil {
				return
			}
			written <- bytes.Clone(buf[:n])
		}
	}()

	t.Cleanup(func() {
		cancel(io.EOF)
		box.Abort(io.EOF)
		_ = clientConn.Close()
		_ = serverConn.Close()
		<-writerDone
	})

	stream := media.NewStream(media.StreamConfig{})
	client := &Client{
		logger:         slog.New(slog.DiscardHandler),
		conn:           clientConn,
		outbox:         box,
		writer:         writer,
		writerDone:     writerDone,
		ctx:            ctx,
		cancel:         cancel,
		virtualDisplay: &virtualDisplayRequest{width: 1920, height: 1080, density: 2},
		media: &mediaSession{
			stream:        stream,
			reconfiguring: true, // holdsDisplayChangesLocked() == true
		},
	}

	// Normal reconfigure is held while reconfiguring == true.
	client.access.Lock()
	if !client.holdsDisplayChangesLocked() {
		client.access.Unlock()
		t.Fatal("expected holdsDisplayChangesLocked() == true")
	}
	if err := client.reconfigureVirtualDisplayLocked(); err != nil {
		client.access.Unlock()
		t.Fatalf("reconfigureVirtualDisplayLocked: %v", err)
	}
	heldCount := len(client.heldDisplay)
	client.access.Unlock()
	if heldCount != 1 {
		t.Fatalf("expected 1 held display change, got %d", heldCount)
	}

	// Forced silence reconfigure bypasses holdsDisplayChangesLocked, sends immediately on wire,
	// and leaves c.heldDisplay empty so a late Answer won't fire a stale reconfigure.
	client.access.Lock()
	err := client.reconfigureVirtualDisplayForceLocked(true)
	heldAfterForce := len(client.heldDisplay)
	client.access.Unlock()
	if err != nil {
		t.Fatalf("reconfigureVirtualDisplayForceLocked(true): %v", err)
	}
	if heldAfterForce != 0 {
		t.Fatalf("expected stale c.heldDisplay to be cleared after forced reconfigure, got %d", heldAfterForce)
	}
	select {
	case msg := <-written:
		if len(msg) == 0 || msg[0] != 0x1d {
			t.Fatalf("expected virtual display message (0x1d) on wire, got len=%d first=%x", len(msg), msg[:min(4, len(msg))])
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for forced virtual display reconfigure on wire")
	}
}

func clearAppleCooldowns() {
	appleCooldownMu.Lock()
	clear(appleSessionClosedByTarget)
	clear(loginCheckClosedByTarget)
	appleCooldownMu.Unlock()
}

func TestAppleSessionCloseCooldownAndConnectWait(t *testing.T) {
	origAppleRemoval := appleSessionRemoval
	origLoginRemoval := loginCheckRemoval
	appleCooldownMu.Lock()
	origAppleMap := maps.Clone(appleSessionClosedByTarget)
	origLoginMap := maps.Clone(loginCheckClosedByTarget)
	clear(appleSessionClosedByTarget)
	clear(loginCheckClosedByTarget)
	appleCooldownMu.Unlock()
	t.Cleanup(func() {
		appleSessionRemoval = origAppleRemoval
		loginCheckRemoval = origLoginRemoval
		appleCooldownMu.Lock()
		appleSessionClosedByTarget = origAppleMap
		loginCheckClosedByTarget = origLoginMap
		appleCooldownMu.Unlock()
	})

	const targetA = "10.0.0.10:5900"
	const targetB = "10.0.0.20:5900"
	appleSessionRemoval = 120 * time.Millisecond
	loginCheckRemoval = 60 * time.Millisecond

	// Non-Apple client CloseWith must NOT record apple cooldown.
	stdClient, _, _, _ := newTestPasteClientFull(t, nil)
	stdClient.options.Address = targetA
	stdClient.info.Dialect = DialectStandard
	_ = stdClient.Close()
	if rem := appleCooldownRemaining(targetA, time.Now()); rem != 0 {
		t.Fatalf("DialectStandard Close() recorded cooldown = %v, want 0", rem)
	}

	// Apple client CloseWith MUST record per-target cooldown for targetA only.
	appleClient, _, _, _ := newTestPasteClientFull(t, nil)
	appleClient.options.Address = targetA
	appleClient.info.Dialect = DialectApple
	_ = appleClient.Close()
	if rem := appleCooldownRemaining(targetA, time.Now()); rem <= 0 {
		t.Fatalf("DialectApple Close() did not record cooldown for %s (rem=%v)", targetA, rem)
	}
	if rem := appleCooldownRemaining(targetB, time.Now()); rem != 0 {
		t.Fatalf("DialectApple Close(%s) leaked cooldown to %s (rem=%v)", targetA, targetB, rem)
	}

	// Apple client Abort MUST also record per-target cooldown.
	clearAppleCooldowns()
	abortClient, _, _, _ := newTestPasteClientFull(t, nil)
	abortClient.options.Address = targetA
	abortClient.info.Dialect = DialectApple
	_ = abortClient.Abort()
	if rem := appleCooldownRemaining(targetA, time.Now()); rem <= 0 {
		t.Fatalf("DialectApple Abort() did not record cooldown for %s (rem=%v)", targetA, rem)
	}

	// appleCooldownRemaining returns max(loginCheckClosed[target] + loginCheckRemoval, appleSessionClosed[target] + appleSessionRemoval).
	clearAppleCooldowns()
	now := time.Now()
	recordLoginCheckClose(targetA, now)
	recordAppleSessionClose(targetA, now)
	if rem := appleCooldownRemaining(targetA, now); rem != appleSessionRemoval {
		t.Fatalf("appleCooldownRemaining = %v, want %v", rem, appleSessionRemoval)
	}
	loginCheckRemoval = 300 * time.Millisecond
	if rem := appleCooldownRemaining(targetA, now); rem != loginCheckRemoval {
		t.Fatalf("appleCooldownRemaining = %v, want %v (max of login and session)", rem, loginCheckRemoval)
	}

	// Map eviction keeps entries bounded to maxCooldownTargets (32).
	clearAppleCooldowns()
	base := time.Now()
	for i := range maxCooldownTargets + 5 {
		recordAppleSessionClose("10.0.0."+strconv.Itoa(i+1)+":5900", base.Add(time.Duration(i)*time.Millisecond))
	}
	appleCooldownMu.Lock()
	mapLen := len(appleSessionClosedByTarget)
	_, oldestPresent := appleSessionClosedByTarget["10.0.0.1:5900"]
	appleCooldownMu.Unlock()
	if mapLen != maxCooldownTargets {
		t.Fatalf("appleSessionClosedByTarget len = %d, want %d", mapLen, maxCooldownTargets)
	}
	if oldestPresent {
		t.Fatal("expected oldest entry to be evicted when exceeding maxCooldownTargets")
	}

	// connect() honors appleSessionRemoval cooldown and cancels promptly on ctx cancel.
	clearAppleCooldowns()
	appleSessionRemoval = 200 * time.Millisecond
	recordAppleSessionClose("127.0.0.1:1", time.Now())

	cancelCtx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	defer cancel()
	start := time.Now()
	err := connect(cancelCtx, &Options{Address: "127.0.0.1:1"}, nil, func(*handshake) error { return nil })
	elapsed := time.Since(start)
	if err == nil || elapsed > 150*time.Millisecond {
		t.Fatalf("canceled connect() during cooldown: err=%v elapsed=%v", err, elapsed)
	}

	// Concurrent close of a 2nd Apple session to the SAME target while a 1st reconnect is waiting:
	// connect() MUST re-check on wakeup and dial >= cooldown after the 2nd close.
	// Meanwhile, dialing a DIFFERENT target MUST NOT be delayed at all!
	listenerA, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listenerA.Close()
	go func() {
		for {
			conn, err := listenerA.Accept()
			if err != nil {
				return
			}
			_ = conn.Close()
		}
	}()

	listenerB, err := net.Listen("tcp", "[::1]:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listenerB.Close()
	go func() {
		for {
			conn, err := listenerB.Accept()
			if err != nil {
				return
			}
			_ = conn.Close()
		}
	}()

	listenerSameHostOtherPort, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listenerSameHostOtherPort.Close()
	go func() {
		for {
			conn, err := listenerSameHostOtherPort.Accept()
			if err != nil {
				return
			}
			_ = conn.Close()
		}
	}()

	clearAppleCooldowns()
	appleSessionRemoval = 100 * time.Millisecond
	addrA := listenerA.Addr().String()
	addrB := listenerB.Addr().String()
	addrASameHostOtherPort := listenerSameHostOtherPort.Addr().String()

	// Record 1st session close on addrA.
	recordAppleSessionClose(addrA, time.Now())

	// Different host addrB MUST connect immediately with zero cooldown wait.
	startB := time.Now()
	if err := connect(context.Background(), &Options{Address: addrB}, nil, func(*handshake) error { return nil }); err != nil {
		t.Fatalf("connect(addrB) failed: %v", err)
	}
	if elapsedB := time.Since(startB); elapsedB >= 50*time.Millisecond {
		t.Fatalf("connect(addrB) was delayed by addrA cooldown: elapsed=%v, want <50ms", elapsedB)
	}

	// Same host on a different port (e.g. relay :5901 vs direct :5900) MUST share the cooldown bucket.
	if normalizeCooldownTarget(addrA) != normalizeCooldownTarget(addrASameHostOtherPort) {
		t.Fatalf("expected same-host ports %q and %q to share cooldown key", addrA, addrASameHostOtherPort)
	}

	// Start reconnect to addrA; while it is sleeping for the 1st cooldown, a 2nd session to addrA closes at ~45ms.
	secondCloseAt := make(chan time.Time, 1)
	go func() {
		time.Sleep(45 * time.Millisecond)
		ts := time.Now()
		recordAppleSessionClose(addrA, ts)
		secondCloseAt <- ts
	}()

	var dialedAt time.Time
	err = connect(context.Background(), &Options{Address: addrA}, nil, func(*handshake) error {
		dialedAt = time.Now()
		return nil
	})
	if err != nil {
		t.Fatalf("connect(addrA) failed: %v", err)
	}
	t2 := <-secondCloseAt
	sinceSecond := dialedAt.Sub(t2)
	if sinceSecond < 85*time.Millisecond {
		t.Fatalf("connect(addrA) dialed %v after 2nd close, want >= ~%v (re-check loop failed)", sinceSecond, appleSessionRemoval)
	}
}

func TestIsProxyTunnelConnAndProbeWithResult(t *testing.T) {
	if !isFakeIPv4Addr(&net.TCPAddr{IP: net.IPv4(198, 18, 0, 1), Port: 5900}) {
		t.Fatal("expected 198.18.0.1 to be detected as FakeIP")
	}
	if !isFakeIPv4Addr(&net.TCPAddr{IP: net.IPv4(198, 19, 255, 254), Port: 5900}) {
		t.Fatal("expected 198.19.255.254 to be detected as FakeIP")
	}
	if isFakeIPv4Addr(&net.TCPAddr{IP: net.IPv4(192, 168, 1, 10), Port: 5900}) {
		t.Fatal("expected 192.168.1.10 not to be FakeIP")
	}

	// Loopback RFB server should produce ViaProxyTunnel == false.
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = conn.Write([]byte("RFB 003.008\n"))
		var reply [12]byte
		_, _ = io.ReadFull(conn, reply[:])
		_, _ = conn.Write([]byte{1, 1})
	}()

	res, err := ProbeWithResult(context.Background(), Options{Address: listener.Addr().String()})
	if err != nil {
		t.Fatalf("ProbeWithResult failed: %v", err)
	}
	if res.ViaProxyTunnel {
		t.Fatal("expected loopback ProbeWithResult.ViaProxyTunnel == false")
	}
	if len(res.Methods) != 1 || res.Methods[0].Type != SecurityNone {
		t.Fatalf("unexpected methods: %+v", res.Methods)
	}
}

type fakeAddrConn struct {
	net.Conn
	local  net.Addr
	remote net.Addr
}

func (c fakeAddrConn) LocalAddr() net.Addr  { return c.local }
func (c fakeAddrConn) RemoteAddr() net.Addr { return c.remote }

func TestClientViaProxyTunnel(t *testing.T) {
	if (&Client{}).ViaProxyTunnel() {
		t.Fatal("expected nil-conn Client.ViaProxyTunnel() == false")
	}
	direct := &Client{conn: fakeAddrConn{
		local:  &net.TCPAddr{IP: net.IPv4(192, 168, 1, 2), Port: 50000},
		remote: &net.TCPAddr{IP: net.IPv4(192, 168, 1, 10), Port: 5900},
	}}
	if direct.ViaProxyTunnel() {
		t.Fatal("expected direct LAN Client.ViaProxyTunnel() == false")
	}
	fakeLocal := &Client{conn: fakeAddrConn{
		local:  &net.TCPAddr{IP: net.IPv4(198, 18, 0, 1), Port: 50000},
		remote: &net.TCPAddr{IP: net.IPv4(192, 168, 1, 10), Port: 5900},
	}}
	if !fakeLocal.ViaProxyTunnel() {
		t.Fatal("expected FakeIP local Client.ViaProxyTunnel() == true")
	}
	fakeRemote := &Client{conn: fakeAddrConn{
		local:  &net.TCPAddr{IP: net.IPv4(192, 168, 1, 2), Port: 50000},
		remote: &net.TCPAddr{IP: net.IPv4(198, 18, 0, 42), Port: 5900},
	}}
	if !fakeRemote.ViaProxyTunnel() {
		t.Fatal("expected FakeIP remote Client.ViaProxyTunnel() == true")
	}
	mappedV6 := &Client{conn: fakeAddrConn{
		local:  &net.TCPAddr{IP: net.ParseIP("::ffff:198.19.1.5"), Port: 50000},
		remote: &net.TCPAddr{IP: net.IPv4(192, 168, 1, 10), Port: 5900},
	}}
	if !mappedV6.ViaProxyTunnel() {
		t.Fatal("expected IPv4-mapped FakeIP Client.ViaProxyTunnel() == true")
	}
}

func TestAppendCompressedPasteboardNoCompressionForImageFlavors(t *testing.T) {
	// Pseudo-random data simulating already-compressed PNG payload.
	pngBytes := make([]byte, 128<<10)
	for i := range pngBytes {
		pngBytes[i] = byte((i*73 + i*i*19 + 11) & 0xff)
	}

	for _, flavor := range []string{
		"public.png",
		"public.jpeg",
		"public.heic",
		"com.compuserve.gif",
		"org.webmproject.webp",
	} {
		t.Run(flavor, func(t *testing.T) {
			cb := &Clipboard{
				Items: []ClipboardItem{{
					Flavors: []ClipboardFlavor{{Type: flavor, Data: pngBytes}},
				}},
			}
			if !isPrecompressedClipboard(cb) {
				t.Fatalf("isPrecompressedClipboard(%s) = false, want true", flavor)
			}
			size := int(pasteboardArchiveSize(cb))
			out, compLen, err := appendCompressedPasteboard(nil, cb, size, maximumPasteboard)
			if err != nil {
				t.Fatalf("appendCompressedPasteboard failed: %v", err)
			}
			if compLen != len(out) || len(out) < 3 {
				t.Fatalf("unexpected output len=%d compLen=%d", len(out), compLen)
			}
			// Zlib header CMF=0x78 (deflate, 32K window), and first deflate block BTYPE bits (bits 1..2) == 00 (stored).
			if out[0] != 0x78 || (out[2]&0x06) != 0x00 {
				t.Fatalf("expected stored zlib block for %s, got header %x", flavor, out[:3])
			}
			// Must round-trip identically via inflatePasteboard + parsePasteboardArchive.
			inflated, err := inflatePasteboard(out, uint32(size))
			if err != nil {
				t.Fatalf("inflatePasteboard failed: %v", err)
			}
			parsed, err := parsePasteboardArchive(inflated)
			if err != nil {
				t.Fatalf("parsePasteboardArchive failed: %v", err)
			}
			if len(parsed.Items) != 1 || len(parsed.Items[0].Flavors) != 1 || !bytes.Equal(parsed.Items[0].Flavors[0].Data, pngBytes) {
				t.Fatal("round-tripped image payload mismatch")
			}
		})
	}

	t.Run("falls back to BestCompression when stored output exceeds limit", func(t *testing.T) {
		compressible := bytes.Repeat([]byte("Z"), 64<<10)
		cb := &Clipboard{
			Items: []ClipboardItem{{
				Flavors: []ClipboardFlavor{{Type: "public.png", Data: compressible}},
			}},
		}
		size := int(pasteboardArchiveSize(cb))
		// Tight limit smaller than stored size forces fallback to BestCompression.
		out, compLen, err := appendCompressedPasteboard(nil, cb, size, 4096)
		if err != nil {
			t.Fatalf("appendCompressedPasteboard fallback failed: %v", err)
		}
		if compLen > 4096 || len(out) != compLen {
			t.Fatalf("expected compressed fallback <= 4096 bytes, got %d", compLen)
		}
		inflated, err := inflatePasteboard(out, uint32(size))
		if err != nil {
			t.Fatalf("inflatePasteboard(fallback) failed: %v", err)
		}
		parsed, err := parsePasteboardArchive(inflated)
		if err != nil || !bytes.Equal(parsed.Items[0].Flavors[0].Data, compressible) {
			t.Fatalf("fallback round-trip failed: err=%v", err)
		}
	})
}

func TestLargeSetClipboardUsesBulkQueueCoalescesAndDoesNotBlockKeys(t *testing.T) {
	// Use a paused pipe connection so we can inspect exact outbox priority vs bulk ordering.
	clientConn, serverConn := net.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	blockFirstRead := make(chan struct{})
	firstStarted := make(chan struct{})
	type wireEvent struct {
		msgType byte
		tag     string
	}
	events := make(chan wireEvent, 32)
	go func() {
		defer serverConn.Close()
		s := newStream(serverConn)
		first := true
		for {
			msgType, err := s.u8()
			if err != nil {
				return
			}
			if first {
				first = false
				close(firstStarted)
				<-blockFirstRead
			}
			switch msgType {
			case 0x04: // KeyEvent
				if err := s.discard(7); err != nil {
					return
				}
				events <- wireEvent{msgType: 0x04}
			case 0x1f: // Pasteboard
				header, err := s.bytes(15)
				if err != nil {
					return
				}
				uncompressed := binary.BigEndian.Uint32(header[7:11])
				compressedSize := binary.BigEndian.Uint32(header[11:15])
				compressed, err := s.bytes(int(compressedSize))
				if err != nil {
					return
				}
				archive, err := inflatePasteboard(compressed, uncompressed)
				if err != nil {
					return
				}
				cb, err := parsePasteboardArchive(archive)
				if err != nil {
					return
				}
				tag := ""
				if len(cb.Items) > 0 && len(cb.Items[0].Flavors) > 0 && len(cb.Items[0].Flavors[0].Data) >= 4 {
					tag = string(cb.Items[0].Flavors[0].Data[:4])
				}
				events <- wireEvent{msgType: 0x1f, tag: tag}
			default:
				return
			}
		}
	}()

	client := &Client{
		handler:         &pasteTestHandler{},
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		mode:            ModeControl,
		running:         true,
		sharedClipboard: true,
		inputReady:      true,
		heldKeys:        make(map[uint32]bool),
	}
	t.Cleanup(func() {
		select {
		case <-blockFirstRead:
		default:
			close(blockFirstRead)
		}
		_ = client.Close()
		clearAppleCooldowns()
	})

	makeLargePNG := func(prefix string) *Clipboard {
		data := make([]byte, 96<<10)
		copy(data, prefix)
		for i := len(prefix); i < len(data); i++ {
			data[i] = byte((i*37 + int(prefix[0])) & 0xff)
		}
		return &Clipboard{
			Items: []ClipboardItem{{
				Flavors: []ClipboardFlavor{{Type: "public.png", Data: data}},
			}},
		}
	}

	// Send first large clipboard to occupy the pipe write (blocked in server reader).
	if err := client.SetClipboard(makeLargePNG("IMG1")); err != nil {
		t.Fatalf("SetClipboard(IMG1): %v", err)
	}
	select {
	case <-firstStarted:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for IMG1 to start writing")
	}

	// While IMG1 is mid-flight, enqueue IMG2, IMG3 (must coalesce to IMG3!) and a KeyEvent (priority!).
	if err := client.SetClipboard(makeLargePNG("IMG2")); err != nil {
		t.Fatalf("SetClipboard(IMG2): %v", err)
	}
	if err := client.SetClipboard(makeLargePNG("IMG3")); err != nil {
		t.Fatalf("SetClipboard(IMG3): %v", err)
	}
	if err := client.SendKey('a', true); err != nil {
		t.Fatalf("SendKey: %v", err)
	}
	// Give keyboard queue goroutine a moment to enqueue IMG2, IMG3, and KeyEvent.
	time.Sleep(30 * time.Millisecond)

	// Unblock reader. Order MUST be: IMG1 (already writing), then KeyEvent (priority beats bulk!), then IMG3 (IMG2 coalesced away).
	close(blockFirstRead)

	var got []wireEvent
	deadline := time.After(2 * time.Second)
	for len(got) < 3 {
		select {
		case ev := <-events:
			got = append(got, ev)
		case <-deadline:
			t.Fatalf("timed out waiting for 3 wire events, got %+v", got)
		}
	}
	if got[0].msgType != 0x1f || got[0].tag != "IMG1" {
		t.Fatalf("event[0] = %+v, want IMG1", got[0])
	}
	if got[1].msgType != 0x04 {
		t.Fatalf("event[1] = %+v, want KeyEvent (0x04) preempting bulk clipboard", got[1])
	}
	if got[2].msgType != 0x1f || got[2].tag != "IMG3" {
		t.Fatalf("event[2] = %+v, want coalesced IMG3 (not IMG2)", got[2])
	}
}

type bellAndClipboardHandler struct {
	pasteTestHandler
	bells chan struct{}
}

func (h *bellAndClipboardHandler) Bell() {
	h.bells <- struct{}{}
}

func TestReceiveLargePasteboardAsyncUnblocksReadLoopAndPreservesOrder(t *testing.T) {
	makeLargeWire := func(tag string) []byte {
		data := make([]byte, 96<<10)
		copy(data, tag)
		for i := len(tag); i < len(data); i++ {
			data[i] = byte((i*53 + int(tag[0])) & 0xff)
		}
		cb := &Clipboard{
			Items: []ClipboardItem{{
				Flavors: []ClipboardFlavor{{Type: "public.png", Data: data}},
			}},
		}
		wire, err := pasteboardMessage(cb, 0)
		if err != nil {
			t.Fatal(err)
		}
		return wire
	}

	wire1 := makeLargeWire("CB01")
	wire2 := makeLargeWire("CB02")
	smallWire, err := pasteboardMessage(NewTextClipboard("small-after-large"), 0)
	if err != nil {
		t.Fatal(err)
	}

	// Stream contains: large pasteboard #1, Bell (0x02), large pasteboard #2, small pasteboard #3.
	var payload bytes.Buffer
	payload.Write(wire1)
	payload.WriteByte(2) // Bell
	payload.Write(wire2)
	payload.Write(smallWire)

	handler := &bellAndClipboardHandler{
		pasteTestHandler: pasteTestHandler{
			clipboard: make(chan *Clipboard, 8),
		},
		bells: make(chan struct{}, 4),
	}
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	clientConn, serverConn := net.Pipe()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	go func() {
		defer serverConn.Close()
		_, _ = io.Copy(io.Discard, serverConn)
	}()

	client := &Client{
		handler:         handler,
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		stream:          newStream(readerConn{Reader: bytes.NewReader(payload.Bytes())}),
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		running:         true,
		pushing:         true,
		sharedClipboard: true,
	}
	t.Cleanup(func() {
		_ = client.Close()
		_ = serverConn.Close()
		clearAppleCooldowns()
	})

	// Receive all 4 messages on the reader loop.
	for i := range 4 {
		if err := client.receiveMessage(); err != nil {
			t.Fatalf("receiveMessage #%d failed: %v", i, err)
		}
	}

	// Bell MUST have been delivered synchronously while large pasteboards are offloaded.
	select {
	case <-handler.bells:
	default:
		t.Fatal("expected Bell to be delivered immediately on read loop")
	}

	// All 3 clipboards MUST arrive on handler.ClipboardReceived in strict FIFO order.
	var received []*Clipboard
	deadline := time.After(2 * time.Second)
	for len(received) < 3 {
		select {
		case cb := <-handler.clipboard:
			received = append(received, cb)
		case <-deadline:
			t.Fatalf("timed out waiting for 3 async clipboards, got %d", len(received))
		}
	}
	if string(received[0].Items[0].Flavors[0].Data[:4]) != "CB01" {
		t.Fatalf("clipboard[0] = %q, want CB01", received[0].Items[0].Flavors[0].Data[:4])
	}
	if string(received[1].Items[0].Flavors[0].Data[:4]) != "CB02" {
		t.Fatalf("clipboard[1] = %q, want CB02", received[1].Items[0].Flavors[0].Data[:4])
	}
	if text, _ := received[2].Text(); text != "small-after-large" {
		t.Fatalf("clipboard[2] = %q, want small-after-large", text)
	}
}

type callbackClipboardHandler struct {
	pasteTestHandler
	onClipboard func(*Clipboard)
}

func (h *callbackClipboardHandler) ClipboardReceived(cb *Clipboard) {
	if h.onClipboard != nil {
		h.onClipboard(cb)
	}
	h.pasteTestHandler.ClipboardReceived(cb)
}

func TestAsyncClipboardReceivedCloseDoesNotDeadlock(t *testing.T) {
	data := make([]byte, 96<<10)
	for i := range data {
		data[i] = byte((i*41 + 7) & 0xff)
	}
	wire, err := pasteboardMessage(&Clipboard{
		Items: []ClipboardItem{{
			Flavors: []ClipboardFlavor{{Type: "public.png", Data: data}},
		}},
	}, 0)
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	clientConn, serverConn := net.Pipe()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()
	go func() {
		defer serverConn.Close()
		_, _ = io.Copy(io.Discard, serverConn)
	}()

	closeCompleted := make(chan error, 1)
	var client *Client
	handler := &callbackClipboardHandler{
		onClipboard: func(*Clipboard) {
			closeCompleted <- client.Close()
		},
	}
	client = &Client{
		handler:         handler,
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		stream:          newStream(readerConn{Reader: bytes.NewReader(wire)}),
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		running:         true,
		pushing:         true,
		sharedClipboard: true,
	}
	t.Cleanup(func() {
		_ = client.Close()
		_ = serverConn.Close()
		clearAppleCooldowns()
	})

	if err := client.receiveMessage(); err != nil {
		t.Fatalf("receiveMessage failed: %v", err)
	}

	select {
	case err := <-closeCompleted:
		if err != nil {
			t.Fatalf("client.Close() inside ClipboardReceived returned error: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("DEADLOCK: client.Close() called synchronously from async ClipboardReceived did not return")
	}

	// Verify the async clipboard receiver goroutine exits cleanly after the callback returns.
	client.clipboardRecv.mu.Lock()
	recvDone := client.clipboardRecv.done
	client.clipboardRecv.mu.Unlock()
	if recvDone == nil {
		t.Fatal("expected async clipboard receiver goroutine to have started")
	}
	select {
	case <-recvDone:
	case <-time.After(2 * time.Second):
		t.Fatal("async clipboard receiver goroutine did not exit cleanly after Close()")
	}
}

func TestSetClipboardSyncAndPasteLargeDoesNotRaceCmdV(t *testing.T) {
	clientConn, serverConn := net.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	blockPasteboardRead := make(chan struct{})
	pasteboardReadStarted := make(chan struct{})
	type wireEvent struct {
		msgType byte
		tag     string
	}
	events := make(chan wireEvent, 16)
	go func() {
		defer serverConn.Close()
		s := newStream(serverConn)
		pausedOnce := false
		for {
			msgType, err := s.u8()
			if err != nil {
				return
			}
			switch msgType {
			case 0x04: // KeyEvent
				if err := s.discard(7); err != nil {
					return
				}
				events <- wireEvent{msgType: 0x04}
			case 0x10: // Encrypted key event
				if err := s.discard(17); err != nil {
					return
				}
				events <- wireEvent{msgType: 0x10}
			case 0x1f: // Pasteboard
				header, err := s.bytes(15)
				if err != nil {
					return
				}
				uncompressed := binary.BigEndian.Uint32(header[7:11])
				compressedSize := binary.BigEndian.Uint32(header[11:15])
				if !pausedOnce {
					pausedOnce = true
					close(pasteboardReadStarted)
					<-blockPasteboardRead
				}
				compressed, err := s.bytes(int(compressedSize))
				if err != nil {
					return
				}
				archive, err := inflatePasteboard(compressed, uncompressed)
				if err != nil {
					return
				}
				cb, err := parsePasteboardArchive(archive)
				if err != nil {
					return
				}
				tag := ""
				if len(cb.Items) > 0 && len(cb.Items[0].Flavors) > 0 && len(cb.Items[0].Flavors[0].Data) >= 4 {
					tag = string(cb.Items[0].Flavors[0].Data[:4])
				}
				events <- wireEvent{msgType: 0x1f, tag: tag}
			default:
				return
			}
		}
	}()

	client := &Client{
		handler:         &pasteTestHandler{},
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		mode:            ModeControl,
		running:         true,
		sharedClipboard: true,
		inputReady:      true,
		heldKeys:        make(map[uint32]bool),
	}
	t.Cleanup(func() {
		select {
		case <-blockPasteboardRead:
		default:
			close(blockPasteboardRead)
		}
		_ = client.Close()
		clearAppleCooldowns()
	})

	data := make([]byte, 96<<10)
	copy(data, "SYNC")
	for i := 4; i < len(data); i++ {
		data[i] = byte((i*31 + 13) & 0xff)
	}
	largeCB := &Clipboard{
		Items: []ClipboardItem{{
			Flavors: []ClipboardFlavor{{Type: "public.png", Data: data}},
		}},
	}

	// Call SetClipboardSync followed by Cmd+V in a goroutine (matching Swift explicit paste flow).
	syncDone := make(chan error, 1)
	go func() {
		if err := client.SetClipboardSync(largeCB); err != nil {
			syncDone <- err
			return
		}
		if err := client.SendKey('v', true); err != nil {
			syncDone <- err
			return
		}
		syncDone <- client.SendKey('v', false)
	}()

	// Wait until 0x1f has started writing on the pipe, then verify SetClipboardSync has NOT returned yet.
	select {
	case <-pasteboardReadStarted:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for large pasteboard write to start")
	}
	select {
	case err := <-syncDone:
		t.Fatalf("SetClipboardSync returned prematurely before 0x1f finished writing to TCP (err=%v)", err)
	case <-time.After(30 * time.Millisecond):
	}

	// Unblock the pipe read: 0x1f MUST arrive completely BEFORE the Cmd+V key events!
	close(blockPasteboardRead)
	select {
	case err := <-syncDone:
		if err != nil {
			t.Fatalf("SetClipboardSync+SendKey failed: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for SetClipboardSync to complete")
	}

	var got []wireEvent
	deadline := time.After(2 * time.Second)
	for len(got) < 3 {
		select {
		case ev := <-events:
			got = append(got, ev)
		case <-deadline:
			t.Fatalf("timed out waiting for 3 wire events, got %+v", got)
		}
	}
	if got[0].msgType != 0x1f || got[0].tag != "SYNC" {
		t.Fatalf("event[0] = %+v, want 0x1f SYNC before Cmd+V", got[0])
	}
	if got[1].msgType != 0x04 || got[2].msgType != 0x04 {
		t.Fatalf("events[1..2] = %+v, want KeyEvents after 0x1f", got[1:])
	}
}

func TestQueuedRestoreInBulkDroppedAfterNewerSmallSetClipboard(t *testing.T) {
	clientConn, serverConn := net.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	gateStarted := make(chan struct{})
	releaseGate := make(chan struct{})
	type wireEvent struct {
		msgType byte
		text    string
	}
	events := make(chan wireEvent, 16)
	go func() {
		defer serverConn.Close()
		// Read only 1 byte directly from the unbuffered pipe (before wrapping in
		// buffered stream) so writer.Write stays genuinely blocked on bytes 1..7
		// of the gate KeyEvent until releaseGate is closed.
		var firstByte [1]byte
		if _, err := io.ReadFull(serverConn, firstByte[:]); err != nil {
			return
		}
		if firstByte[0] != 0x04 {
			return
		}
		close(gateStarted)
		<-releaseGate
		var restGate [7]byte
		if _, err := io.ReadFull(serverConn, restGate[:]); err != nil {
			return
		}
		events <- wireEvent{msgType: 0x04}

		s := newStream(serverConn)
		for {
			msgType, err := s.u8()
			if err != nil {
				return
			}
			switch msgType {
			case 0x04: // KeyEvent
				if err := s.discard(7); err != nil {
					return
				}
				events <- wireEvent{msgType: 0x04}
			case 0x1f: // Pasteboard
				header, err := s.bytes(15)
				if err != nil {
					return
				}
				uncompressed := binary.BigEndian.Uint32(header[7:11])
				compressedSize := binary.BigEndian.Uint32(header[11:15])
				compressed, err := s.bytes(int(compressedSize))
				if err != nil {
					return
				}
				archive, err := inflatePasteboard(compressed, uncompressed)
				if err != nil {
					return
				}
				cb, err := parsePasteboardArchive(archive)
				if err != nil {
					return
				}
				text, _ := cb.Text()
				events <- wireEvent{msgType: 0x1f, text: text}
			default:
				return
			}
		}
	}()

	client := &Client{
		handler:         &pasteTestHandler{},
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		mode:            ModeControl,
		running:         true,
		sharedClipboard: true,
		inputReady:      true,
		heldKeys:        make(map[uint32]bool),
	}
	t.Cleanup(func() {
		select {
		case <-releaseGate:
		default:
			close(releaseGate)
		}
		_ = client.Close()
		clearAppleCooldowns()
	})

	// Step 1: Block writer mid-write on a gate KeyEvent.
	if err := client.SendKey('g', true); err != nil {
		t.Fatalf("SendKey(gate): %v", err)
	}
	select {
	case <-gateStarted:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for gate KeyEvent to block writer")
	}

	// Step 2: Queue a restorePasteboard into outbox.bulk while writer is blocked.
	run := &textPaste{
		saved: NewTextClipboard("stale-restore"),
		due:   time.Now().Add(-time.Second),
	}
	client.access.Lock()
	client.keyboard.paste = run
	client.access.Unlock()
	client.restorePasteboard(run)

	// Wait deterministically until executeBulkClipboardTask has enqueued the restore into outbox.bulk.
	deadline := time.Now().Add(time.Second)
	for box.BulkLen() != 1 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for restorePasteboard to enqueue into outbox.bulk")
		}
		time.Sleep(time.Millisecond)
	}

	// Step 3: Push a newer small SetClipboard to outbox.priority, incrementing clipboardGen.
	if err := client.SetClipboardSync(NewTextClipboard("newer-small")); err != nil {
		t.Fatalf("SetClipboardSync(newer-small): %v", err)
	}
	// Push a trailing sentinel KeyEvent so we can verify deterministically that no stale restore follows.
	if err := client.SendKey('z', true); err != nil {
		t.Fatalf("SendKey(sentinel): %v", err)
	}

	// Step 4: Unblock the writer. Wire order MUST be [gate(0x04), newer-small(0x1f), sentinel(0x04)] with NO stale-restore!
	close(releaseGate)

	var got []wireEvent
	waitDeadline := time.After(2 * time.Second)
	for len(got) < 3 {
		select {
		case ev := <-events:
			got = append(got, ev)
		case <-waitDeadline:
			t.Fatalf("timed out waiting for 3 wire events, got %+v", got)
		}
	}
	if got[0].msgType != 0x04 {
		t.Fatalf("event[0] = %+v, want gate KeyEvent", got[0])
	}
	if got[1].msgType != 0x1f || got[1].text != "newer-small" {
		t.Fatalf("event[1] = %+v, want newer-small", got[1])
	}
	if got[2].msgType != 0x04 {
		t.Fatalf("event[2] = %+v, want sentinel KeyEvent (got stale restore?)", got[2])
	}
	// Ensure no extra restore message was written after the sentinel either.
	select {
	case extra := <-events:
		t.Fatalf("unexpected extra wire event after sentinel (stale restore leaked): %+v", extra)
	case <-time.After(50 * time.Millisecond):
	}
}

func TestAsyncLargePasteboardDoesNotWakeNewerRequestClipboardWaiter(t *testing.T) {
	makeLargeWire := func(tag string) []byte {
		data := make([]byte, 96<<10)
		copy(data, tag)
		for i := len(tag); i < len(data); i++ {
			data[i] = byte((i*59 + int(tag[0])) & 0xff)
		}
		wire, err := pasteboardMessage(&Clipboard{
			Items: []ClipboardItem{{
				Flavors: []ClipboardFlavor{{Type: "public.png", Data: data}},
			}},
		}, 0)
		if err != nil {
			t.Fatal(err)
		}
		return wire
	}

	wireBlocker := makeLargeWire("BLK0")
	wireOldLarge := makeLargeWire("OLD1")
	wireFreshSmall, err := pasteboardMessage(NewTextClipboard("fresh-reply"), 0)
	if err != nil {
		t.Fatal(err)
	}

	blockerEntered := make(chan struct{})
	releaseBlocker := make(chan struct{})
	received := make(chan *Clipboard, 8)
	var firstBlocked bool
	handler := &callbackClipboardHandler{
		onClipboard: func(cb *Clipboard) {
			if !firstBlocked {
				firstBlocked = true
				close(blockerEntered)
				<-releaseBlocker
			}
			received <- cb
		},
	}

	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	clientConn, serverConn := net.Pipe()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()
	go func() {
		defer serverConn.Close()
		_, _ = io.Copy(io.Discard, serverConn)
	}()

	client := &Client{
		handler:         handler,
		logger:          slog.New(slog.DiscardHandler),
		conn:            clientConn,
		outbox:          box,
		writer:          writer,
		writerDone:      writerDone,
		ctx:             ctx,
		cancel:          cancel,
		info:            ServerInfo{Dialect: DialectApple},
		running:         true,
		pushing:         true,
		sharedClipboard: true,
	}
	t.Cleanup(func() {
		select {
		case <-releaseBlocker:
		default:
			close(releaseBlocker)
		}
		_ = client.Close()
		_ = serverConn.Close()
		clearAppleCooldowns()
	})

	// 1. Feed BLK0 so the async worker starts and blocks inside ClipboardReceived.
	client.stream = newStream(readerConn{Reader: bytes.NewReader(wireBlocker[1:])})
	if err := client.receivePasteboard(); err != nil {
		t.Fatalf("receivePasteboard(BLK0): %v", err)
	}
	select {
	case <-blockerEntered:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for async worker to enter ClipboardReceived(BLK0)")
	}

	// 2. While async worker is busy (and NO waiters yet), read OLD1 (>64 KiB) from wire -> queued async.
	client.stream = newStream(readerConn{Reader: bytes.NewReader(wireOldLarge[1:])})
	if err := client.receivePasteboard(); err != nil {
		t.Fatalf("receivePasteboard(OLD1): %v", err)
	}

	// 3. Register a RequestClipboard waiter AFTER OLD1 was already read from the wire.
	waiter := make(chan *Clipboard, 1)
	client.access.Lock()
	client.keyboard.pasteboardWaiters = append(client.keyboard.pasteboardWaiters, waiter)
	client.access.Unlock()

	// 4. Release async worker so BLK0 finishes and OLD1 is processed asynchronously.
	close(releaseBlocker)

	// Wait for both BLK0 and OLD1 to reach ClipboardReceived.
	for i, wantTag := range []string{"BLK0", "OLD1"} {
		select {
		case cb := <-received:
			gotTag := string(cb.Items[0].Flavors[0].Data[:4])
			if gotTag != wantTag {
				t.Fatalf("received[%d] = %q, want %q", i, gotTag, wantTag)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for async clipboard %q", wantTag)
		}
	}

	// 5. Assert OLD1 did NOT wake the newer waiter!
	select {
	case wrong := <-waiter:
		t.Fatalf("in-flight async OLD1 erroneously woke newer RequestClipboard waiter: %+v", wrong)
	default:
	}

	// 6. Now feed the fresh synchronous reply: waiter MUST receive "fresh-reply".
	client.stream = newStream(readerConn{Reader: bytes.NewReader(wireFreshSmall[1:])})
	if err := client.receivePasteboard(); err != nil {
		t.Fatalf("receivePasteboard(fresh-reply): %v", err)
	}
	select {
	case cb := <-waiter:
		if text, ok := cb.Text(); !ok || text != "fresh-reply" {
			t.Fatalf("waiter received %q (ok=%v), want 'fresh-reply'", text, ok)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for fresh-reply to satisfy waiter")
	}
}

type blockingMediaSink struct {
	onStopped func(error)
	calls     atomic.Int32
}

func (s *blockingMediaSink) VideoFormat(media.VideoFormat)         {}
func (s *blockingMediaSink) VideoAccessUnit(media.VideoAccessUnit) {}
func (s *blockingMediaSink) AudioFormat(media.AudioFormat)         {}
func (s *blockingMediaSink) AudioPacket(media.AudioPacket)         {}
func (s *blockingMediaSink) StreamStopped(err error) {
	s.calls.Add(1)
	if s.onStopped != nil {
		s.onStopped(err)
	}
}

func TestStopMediaStreamCompletesNotifyStoppedSynchronously(t *testing.T) {
	newClientWithMedia := func(t *testing.T, sink media.Sink) (*Client, *mediaSession) {
		t.Helper()
		clientConn, serverConn := net.Pipe()
		ctx, cancel := context.WithCancelCause(context.Background())
		box := outbox.New()
		writer := outbox.NewWriter(clientConn)
		writerDone := make(chan struct{})
		go func() {
			defer close(writerDone)
			_ = writer.Run(ctx, box)
		}()
		go func() {
			defer serverConn.Close()
			_, _ = io.Copy(io.Discard, serverConn)
		}()
		t.Cleanup(func() {
			cancel(io.EOF)
			box.Abort(io.EOF)
			_ = clientConn.Close()
			_ = serverConn.Close()
			<-writerDone
		})

		client := &Client{
			logger:     slog.New(slog.DiscardHandler),
			conn:       clientConn,
			outbox:     box,
			writer:     writer,
			writerDone: writerDone,
			ctx:        ctx,
			cancel:     cancel,
			running:    true,
		}
		session := &mediaSession{
			sink: sink,
		}
		session.stream = media.NewStream(media.StreamConfig{
			Sink: &mediaSink{Sink: sink, client: client, session: session},
		})
		client.media = session
		return client, session
	}

	t.Run("planned StopMediaStream runs StreamStopped(nil) synchronously and once", func(t *testing.T) {
		var callbackDone atomic.Bool
		var gotErr error
		sink := &blockingMediaSink{
			onStopped: func(err error) {
				gotErr = err
				time.Sleep(25 * time.Millisecond)
				callbackDone.Store(true)
			},
		}
		client, _ := newClientWithMedia(t, sink)

		if err := client.StopMediaStream(); err != nil {
			t.Fatalf("StopMediaStream: %v", err)
		}
		if !callbackDone.Load() {
			t.Fatal("StopMediaStream returned before StreamStopped callback completed")
		}
		if gotErr != nil {
			t.Fatalf("StreamStopped err = %v, want nil", gotErr)
		}
		// Give any suppressed Stream.Close goroutine time to run and confirm no duplicate call.
		time.Sleep(30 * time.Millisecond)
		if got := sink.calls.Load(); got != 1 {
			t.Fatalf("StreamStopped call count = %d, want 1", got)
		}
	})

	t.Run("StopMediaStream waits for concurrent in-flight StreamStopped(nil) before returning", func(t *testing.T) {
		entered := make(chan struct{})
		release := make(chan struct{})
		var callbackFinished atomic.Bool
		sink := &blockingMediaSink{
			onStopped: func(error) {
				close(entered)
				<-release
				callbackFinished.Store(true)
			},
		}
		client, session := newClientWithMedia(t, sink)

		// Race: a concurrent Stream.stop(nil) goroutine enters notifyStopped(nil) before StopMediaStream.
		go func() {
			(&mediaSink{Sink: sink, client: client, session: session}).StreamStopped(nil)
		}()
		select {
		case <-entered:
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for racing StreamStopped to enter callback")
		}

		stopReturned := make(chan error, 1)
		go func() {
			stopReturned <- client.StopMediaStream()
		}()

		select {
		case err := <-stopReturned:
			t.Fatalf("StopMediaStream returned prematurely while racing StreamStopped was still running (err=%v)", err)
		case <-time.After(40 * time.Millisecond):
		}

		close(release)
		select {
		case err := <-stopReturned:
			if err != nil {
				t.Fatalf("StopMediaStream: %v", err)
			}
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for StopMediaStream after releasing racing callback")
		}
		if !callbackFinished.Load() {
			t.Fatal("expected racing StreamStopped callback to finish before StopMediaStream returned")
		}
		if got := sink.calls.Load(); got != 1 {
			t.Fatalf("StreamStopped call count = %d, want 1", got)
		}
	})
}
