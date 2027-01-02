package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log"
	"math/rand"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

func TestPSKGenLoadAndWriteFile(t *testing.T) {
	pskHex, err := GeneratePSKHex()
	if err != nil {
		t.Fatalf("GeneratePSKHex: %v", err)
	}
	if len(pskHex) != 64 {
		t.Fatalf("expected 64-char hex PSK, got len=%d (%q)", len(pskHex), pskHex)
	}

	tmpDir := t.TempDir()
	keyPath := filepath.Join(tmpDir, "nested", "psk.key")
	if err := WritePSKFile(keyPath, pskHex); err != nil {
		t.Fatalf("WritePSKFile: %v", err)
	}
	info, err := os.Stat(keyPath)
	if err != nil {
		t.Fatalf("Stat(%s): %v", keyPath, err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 keyfile permissions, got %#o", perm)
	}

	// Precedence: flag > file > env.
	got, src, err := LoadPSK("flag-secret", keyPath, "env-secret")
	if err != nil || string(got) != "flag-secret" || src != "flag" {
		t.Fatalf("flag precedence failed: got=%q src=%q err=%v", got, src, err)
	}
	got, src, err = LoadPSK("", keyPath, "env-secret")
	if err != nil || string(got) != pskHex || src != "file:"+keyPath {
		t.Fatalf("file precedence failed: got=%q src=%q err=%v", got, src, err)
	}
	got, src, err = LoadPSK("", "", "env-secret")
	if err != nil || string(got) != "env-secret" || src != "env:OSS_RELAY_PSK" {
		t.Fatalf("env precedence failed: got=%q src=%q err=%v", got, src, err)
	}
	if _, _, err := LoadPSK("", "", ""); err == nil {
		t.Fatal("expected error when no PSK source is configured")
	}
}

func TestRunSelfCheckAgainstMockRFB(t *testing.T) {
	if _, _, err := DiscoverLocalSourceIP(""); err != nil {
		t.Skipf("skipping live local-src self-check (no non-loopback IPv4 interface): %v", err)
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("mock rfb listen: %v", err)
	}
	defer ln.Close()

	peerIPCh := make(chan netip.Addr, 1)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		if ta, ok := conn.RemoteAddr().(*net.TCPAddr); ok {
			if ip, ok := netip.AddrFromSlice(ta.IP); ok {
				peerIPCh <- ip.Unmap()
			}
		}
		_, _ = conn.Write([]byte("RFB 003.889\n"))
		_, _ = io.Copy(io.Discard, conn)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	rep, err := RunSelfCheck(ctx, ln.Addr().String(), "")
	if err != nil {
		t.Fatalf("RunSelfCheck failed: %v", err)
	}
	if rep.RFBBanner != "RFB 003.889" {
		t.Fatalf("unexpected RFB banner: %q", rep.RFBBanner)
	}
	if !rep.UDPBidirectional || rep.UDPPairPort == 0 {
		t.Fatalf("expected bidirectional same-port UDP pair check to pass, got %+v", rep)
	}
	select {
	case seenIP := <-peerIPCh:
		if seenIP != rep.LocalSrcIP {
			t.Fatalf("mock screensharingd saw peer IP %s, expected distinct localSrcIP %s", seenIP, rep.LocalSrcIP)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for mock RFB server to observe peer IP")
	}
}

// lossyUDPBridge injects configurable forward loss + jitter between two UDP endpoints.
type lossyUDPBridge struct {
	txSide *net.UDPConn
	rxSide *net.UDPConn

	txAddr atomic.Pointer[net.UDPAddr]
	rxAddr atomic.Pointer[net.UDPAddr]

	stopCh chan struct{}
	closed atomic.Bool
	wg     sync.WaitGroup
}

func newLossyUDPBridge(fwdDropRate float64, seed int64) (*lossyUDPBridge, error) {
	txSide, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		return nil, err
	}
	rxSide, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		_ = txSide.Close()
		return nil, err
	}
	b := &lossyUDPBridge{
		txSide: txSide,
		rxSide: rxSide,
		stopCh: make(chan struct{}),
	}
	b.wg.Add(2)
	go b.forwardLoop(fwdDropRate, seed)
	go b.reverseLoop(seed + 1009)
	return b, nil
}

func (b *lossyUDPBridge) SetEndpoints(tx, rx *net.UDPAddr) {
	b.txAddr.Store(tx)
	b.rxAddr.Store(rx)
}

func (b *lossyUDPBridge) TxSideAddr() *net.UDPAddr { return b.txSide.LocalAddr().(*net.UDPAddr) }
func (b *lossyUDPBridge) RxSideAddr() *net.UDPAddr { return b.rxSide.LocalAddr().(*net.UDPAddr) }

func (b *lossyUDPBridge) forwardLoop(dropRate float64, seed int64) {
	defer b.wg.Done()
	rng := rand.New(rand.NewSource(seed))
	buf := make([]byte, 2048)
	for {
		n, _, err := b.txSide.ReadFromUDP(buf)
		if err != nil {
			if b.closed.Load() {
				return
			}
			continue
		}
		if dropRate > 0 && rng.Float64() < dropRate {
			continue
		}
		dst := b.rxAddr.Load()
		if dst == nil {
			continue
		}
		pkt := make([]byte, n)
		copy(pkt, buf[:n])
		delay := 3*time.Millisecond + time.Duration(rng.Intn(2000))*time.Microsecond
		time.AfterFunc(delay, func() {
			select {
			case <-b.stopCh:
				return
			default:
				_, _ = b.rxSide.WriteToUDP(pkt, dst)
			}
		})
	}
}

func (b *lossyUDPBridge) reverseLoop(seed int64) {
	defer b.wg.Done()
	rng := rand.New(rand.NewSource(seed))
	buf := make([]byte, 2048)
	for {
		n, _, err := b.rxSide.ReadFromUDP(buf)
		if err != nil {
			if b.closed.Load() {
				return
			}
			continue
		}
		dst := b.txAddr.Load()
		if dst == nil {
			continue
		}
		pkt := make([]byte, n)
		copy(pkt, buf[:n])
		delay := 3*time.Millisecond + time.Duration(rng.Intn(1500))*time.Microsecond
		time.AfterFunc(delay, func() {
			select {
			case <-b.stopCh:
				return
			default:
				_, _ = b.txSide.WriteToUDP(pkt, dst)
			}
		})
	}
}

func (b *lossyUDPBridge) Close() {
	if b.closed.Swap(true) {
		return
	}
	close(b.stopCh)
	_ = b.txSide.Close()
	_ = b.rxSide.Close()
	b.wg.Wait()
}

// allocUnprivilegedLoopbackUDP binds a 127.0.0.1 UDP socket on a port >= 1024.
func allocUnprivilegedLoopbackUDP(t *testing.T) (*net.UDPConn, uint16) {
	t.Helper()
	for i := 0; i < 16; i++ {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatalf("ListenUDP(127.0.0.1:0): %v", err)
		}
		p := uint16(c.LocalAddr().(*net.UDPAddr).Port)
		if p >= relay.MinMediaPort {
			return c, p
		}
		_ = c.Close()
	}
	t.Fatal("failed to allocate unprivileged loopback UDP port >= 1024")
	return nil, 0
}

func TestDaemonEndToEndRFBControlAndBidirectionalMediaLoss(t *testing.T) {
	if _, _, err := DiscoverLocalSourceIP(""); err != nil {
		t.Skipf("skipping end-to-end zero-sudo daemon test (no active non-loopback IPv4 interface): %v", err)
	}

	// 1. Mock local Apple screensharingd RFB TCP server on 127.0.0.1:0.
	rfbLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("mock screensharingd listen: %v", err)
	}
	defer rfbLn.Close()

	rfbPeerIPCh := make(chan netip.Addr, 1)
	rfbEchoDone := make(chan error, 1)
	go func() {
		conn, err := rfbLn.Accept()
		if err != nil {
			rfbEchoDone <- err
			return
		}
		defer conn.Close()
		if ta, ok := conn.RemoteAddr().(*net.TCPAddr); ok {
			if ip, ok := netip.AddrFromSlice(ta.IP); ok {
				rfbPeerIPCh <- ip.Unmap()
			}
		}
		// Send Apple RFB banner and echo opaque encrypted client bytes verbatim.
		if _, err := conn.Write([]byte("RFB 003.889\n")); err != nil {
			rfbEchoDone <- err
			return
		}
		buf := make([]byte, 64)
		n, err := io.ReadFull(conn, buf[:24])
		if err != nil {
			rfbEchoDone <- err
			return
		}
		_, err = conn.Write(buf[:n])
		rfbEchoDone <- err
	}()

	// 2. Mock local Apple ScreensharingAgent UDP sockets on 127.0.0.1:P_video & 127.0.0.1:P_audio.
	agentVideoConn, videoPort := allocUnprivilegedLoopbackUDP(t)
	defer agentVideoConn.Close()
	agentAudioConn, audioPort := allocUnprivilegedLoopbackUDP(t)
	defer agentAudioConn.Close()

	// 3. Start production oss-relayd Daemon on ephemeral test ports.
	psk, err := GeneratePSKHex()
	if err != nil {
		t.Fatalf("GeneratePSKHex: %v", err)
	}
	daemon, err := NewDaemon(Config{
		RFBListen:      "127.0.0.1:0",
		RFBUpstream:    rfbLn.Addr().String(),
		ControlListen:  "127.0.0.1:0",
		VideoListen:    "127.0.0.1:0",
		AudioListen:    "127.0.0.1:0",
		PSK:            []byte(psk),
		DefaultMode:    relay.ModePhase2FECRTX,
		MaxPayloadSize: relay.DefaultTunnelMaxPayloadSize,
		Logger:         log.New(io.Discard, "", 0),
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	daemon.Start()
	defer daemon.Close()

	if daemon.VideoAddr().Port == daemon.AudioAddr().Port {
		t.Fatalf("Video (AC_VI) and Audio (AC_VO) outer ports must be distinct, both=%d", daemon.VideoAddr().Port)
	}

	// 4. Verify transparent TCP RFB proxy (<client> <-> oss-relayd <-> 127.0.0.1:rfb)
	//    AND verify screensharingd observed distinct local source IP (<en0_ip> != 127.0.0.1).
	rfbClient, err := net.DialTimeout("tcp4", daemon.RFBAddr().String(), 3*time.Second)
	if err != nil {
		t.Fatalf("dial rfb proxy: %v", err)
	}
	_ = rfbClient.SetDeadline(time.Now().Add(3 * time.Second))
	var banner [12]byte
	if _, err := io.ReadFull(rfbClient, banner[:]); err != nil {
		t.Fatalf("read proxied RFB banner: %v", err)
	}
	if string(banner[:]) != "RFB 003.889\n" {
		t.Fatalf("unexpected proxied banner: %q", string(banner[:]))
	}
	opaqueRFB := []byte("E2E-AES-128-CBC-RFB-0x1c")
	if _, err := rfbClient.Write(opaqueRFB); err != nil {
		t.Fatalf("write opaque RFB bytes: %v", err)
	}
	echo := make([]byte, len(opaqueRFB))
	if _, err := io.ReadFull(rfbClient, echo); err != nil {
		t.Fatalf("read echoed RFB bytes: %v", err)
	}
	if !bytes.Equal(echo, opaqueRFB) {
		t.Fatalf("RFB proxy altered bytes: got %q want %q", echo, opaqueRFB)
	}
	_ = rfbClient.Close()

	if err := <-rfbEchoDone; err != nil {
		t.Fatalf("mock screensharingd error: %v", err)
	}
	seenRFBIP := <-rfbPeerIPCh
	if seenRFBIP != daemon.LocalSrcIP() {
		t.Fatalf("screensharingd saw RFB peer IP %s, expected daemon LocalSrcIP %s", seenRFBIP, daemon.LocalSrcIP())
	}

	// 5. Create lossy UDP bridges (~8% forward drop) for Video (AC_VI) and Audio (AC_VO).
	videoBridge, err := newLossyUDPBridge(0.08, 4242)
	if err != nil {
		t.Fatalf("videoBridge: %v", err)
	}
	defer videoBridge.Close()
	audioBridge, err := newLossyUDPBridge(0.08, 9191)
	if err != nil {
		t.Fatalf("audioBridge: %v", err)
	}
	defer audioBridge.Close()

	const sessionID uint32 = 0x51A1E027
	const totalVideoPkts = 200
	const totalAudioPkts = 40

	var (
		vMu          sync.Mutex
		vDelivered   = make(map[uint32][]byte, totalVideoPkts)
		vDupLeaks    atomic.Uint64
		vRTCPCount   atomic.Uint64
		aMu          sync.Mutex
		aDelivered   = make(map[uint32][]byte, totalAudioPkts)
		aDupLeaks    atomic.Uint64
		aRTCPCount   atomic.Uint64
	)

	videoRx, err := relay.NewReceiverRelay(relay.ReceiverConfig{
		SessionID:  sessionID,
		Mode:       relay.ModePhase2FECRTX,
		SenderAddr: videoBridge.RxSideAddr(),
		OnDeliver: func(leg relay.LegID, payload []byte, recovered bool, isRTCP bool) {
			if isRTCP {
				vRTCPCount.Add(1)
				return
			}
			id := binary.BigEndian.Uint32(payload[12:16])
			vMu.Lock()
			if _, dup := vDelivered[id]; dup {
				vDupLeaks.Add(1)
			} else {
				cp := make([]byte, len(payload))
				copy(cp, payload)
				vDelivered[id] = cp
			}
			vMu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("videoRx: %v", err)
	}
	defer videoRx.Close()

	audioRx, err := relay.NewReceiverRelay(relay.ReceiverConfig{
		SessionID:  sessionID,
		Mode:       relay.ModePhase2FECRTX,
		SenderAddr: audioBridge.RxSideAddr(),
		OnDeliver: func(leg relay.LegID, payload []byte, recovered bool, isRTCP bool) {
			if isRTCP {
				aRTCPCount.Add(1)
				return
			}
			id := binary.BigEndian.Uint32(payload[12:16])
			aMu.Lock()
			if _, dup := aDelivered[id]; dup {
				aDupLeaks.Add(1)
			} else {
				cp := make([]byte, len(payload))
				copy(cp, payload)
				aDelivered[id] = cp
			}
			aMu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("audioRx: %v", err)
	}
	defer audioRx.Close()

	videoBridge.SetEndpoints(daemon.VideoAddr(), videoRx.LocalAddr())
	audioBridge.SetEndpoints(daemon.AudioAddr(), audioRx.LocalAddr())

	// 6. Authenticated ControlClient.OpenSession (KeepAlive=true, Generation=1).
	ctrlCli, err := relay.NewControlClient([]byte(psk))
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	announcedPorts := relay.RelayPorts{
		Video: relay.RelayPortSpec{Port: videoPort, Enabled: true, HDR: true},
		Audio: relay.RelayPortSpec{Port: audioPort, Enabled: true},
	}
	ctrlSess, resp, err := ctrlCli.OpenSession(context.Background(), daemon.ControlAddr().String(), relay.AnnounceRequest{
		SessionToken:       "ios-client-session-1",
		SessionID:          sessionID,
		Generation:         1,
		Mode:               relay.ModePhase2FECRTX,
		Ports:              announcedPorts,
		ClientUDPAddr:      videoBridge.TxSideAddr().String(),
		ClientAudioUDPAddr: audioBridge.TxSideAddr().String(),
	})
	if err != nil {
		t.Fatalf("ControlClient.OpenSession: %v", err)
	}
	defer ctrlSess.Close()

	if !resp.Accepted || resp.Generation != 1 || resp.RelayUDPPort != uint16(daemon.VideoAddr().Port) || resp.RelayAudioUDPPort != uint16(daemon.AudioAddr().Port) {
		t.Fatalf("unexpected AnnounceResponse: %+v", resp)
	}

	// Allow initial Ping/Pong RTT warm-up.
	time.Sleep(35 * time.Millisecond)

	// 7. Collect uplink packets arriving at mock ScreensharingAgent local UDP sockets!
	videoUplinks := make(chan []byte, 16)
	audioUplinks := make(chan []byte, 16)
	stopAgents := make(chan struct{})
	var agentWg sync.WaitGroup
	agentWg.Add(2)
	go func() {
		defer agentWg.Done()
		buf := make([]byte, 2048)
		for {
			_ = agentVideoConn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
			n, from, err := agentVideoConn.ReadFromUDP(buf)
			if err != nil {
				select {
				case <-stopAgents:
					return
				default:
					continue
				}
			}
			// Verify packet arrived from daemon's distinct <localSrcIP>:videoPort!
			fromIP, _ := netip.AddrFromSlice(from.IP)
			if fromIP.Unmap() != daemon.LocalSrcIP() || uint16(from.Port) != videoPort {
				continue
			}
			cp := make([]byte, n)
			copy(cp, buf[:n])
			videoUplinks <- cp
		}
	}()
	go func() {
		defer agentWg.Done()
		buf := make([]byte, 2048)
		for {
			_ = agentAudioConn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
			n, from, err := agentAudioConn.ReadFromUDP(buf)
			if err != nil {
				select {
				case <-stopAgents:
					return
				default:
					continue
				}
			}
			fromIP, _ := netip.AddrFromSlice(from.IP)
			if fromIP.Unmap() != daemon.LocalSrcIP() || uint16(from.Port) != audioPort {
				continue
			}
			cp := make([]byte, n)
			copy(cp, buf[:n])
			audioUplinks <- cp
		}
	}()

	// 8. Stream downlink Video SRTP + SRTCP and Audio SRTP + SRTCP from mock ScreensharingAgent
	//    (127.0.0.1:P -> <localSrcIP>:P -> oss-relayd -> lossy bridges -> client ReceiverRelays).
	relayLocalVideoAddr := &net.UDPAddr{IP: net.IP(daemon.LocalSrcIP().AsSlice()), Port: int(videoPort)}
	relayLocalAudioAddr := &net.UDPAddr{IP: net.IP(daemon.LocalSrcIP().AsSlice()), Port: int(audioPort)}

	rng := rand.New(rand.NewSource(2025))
	expectedVideo := make([][]byte, totalVideoPkts+1)
	expectedAudio := make([][]byte, totalAudioPkts+1)

	// Send startup client uplink SRTCP RR packets first (just like real Apple Screen Sharing!).
	clientVideoRR := []byte{0x80, 201, 0, 1, 0xCA, 0xFE, 0xBA, 0xBE}
	clientAudioRR := []byte{0x80, 201, 0, 1, 0xAA, 0xDD, 0x10, 0x01}
	if err := videoRx.SendUplink(relay.LegVideo1, clientVideoRR, true, false); err != nil {
		t.Fatalf("videoRx.SendUplink(RR): %v", err)
	}
	if err := audioRx.SendUplink(relay.LegAudio, clientAudioRR, true, false); err != nil {
		t.Fatalf("audioRx.SendUplink(RR): %v", err)
	}

	for i := 1; i <= totalVideoPkts; i++ {
		sz := 400 + rng.Intn(940) // 400..1339B <= 1360B default MTU budget
		pkt := make([]byte, sz)
		pkt[0] = 0x80
		pkt[1] = 100
		if i%15 == 0 {
			pkt[1] |= 0x80 // RTP marker
		}
		binary.BigEndian.PutUint16(pkt[2:4], uint16(i))
		binary.BigEndian.PutUint32(pkt[12:16], uint32(i))
		rng.Read(pkt[16:])
		expectedVideo[i] = pkt

		if _, err := agentVideoConn.WriteToUDP(pkt, relayLocalVideoAddr); err != nil {
			t.Fatalf("agentVideoConn.WriteToUDP(%d): %v", i, err)
		}
		if i%5 == 0 && i/5 <= totalAudioPkts {
			aIdx := i / 5
			apkt := make([]byte, 160)
			apkt[0] = 0x80
			apkt[1] = 101
			binary.BigEndian.PutUint16(apkt[2:4], uint16(aIdx))
			binary.BigEndian.PutUint32(apkt[12:16], uint32(aIdx))
			rng.Read(apkt[16:])
			expectedAudio[aIdx] = apkt
			if _, err := agentAudioConn.WriteToUDP(apkt, relayLocalAudioAddr); err != nil {
				t.Fatalf("agentAudioConn.WriteToUDP(%d): %v", aIdx, err)
			}
		}
		if i == 60 || i == 120 {
			// Downlink SRTCP SR (PT=200) must bypass video FEC and arrive with isRTCP=true.
			sr := []byte{0x80, 200, 0, 6, 0x11, 0x22, 0x33, byte(i)}
			_, _ = agentVideoConn.WriteToUDP(sr, relayLocalVideoAddr)
		}
		time.Sleep(800 * time.Microsecond)
	}
	// Send one downlink audio SRTCP SR.
	_, _ = agentAudioConn.WriteToUDP([]byte{0x80, 200, 0, 6, 0x44, 0x55, 0x66, 0x77}, relayLocalAudioAddr)

	// Drain video & audio recovery loops BEFORE sending uplink FIR (so pre-FIR RTX isn't cancelled mid-stream).
	time.Sleep(180 * time.Millisecond)
	videoRx.Drain()
	audioRx.Drain()

	// 9. Send uplink FIR (duplicated 2x on wire, deduplicated to strictly 1 at agentVideoConn!).
	clientFIR := []byte{0x81, 206, 0, 4, 0xF1, 0xF2, 0xF3, 0xF4}
	if err := videoRx.SendUplink(relay.LegVideo1, clientFIR, true, true); err != nil {
		t.Fatalf("videoRx.SendUplink(FIR): %v", err)
	}
	time.Sleep(60 * time.Millisecond)

	close(stopAgents)
	agentWg.Wait()

	// Verify downlink Video & Audio integrity under 8% loss.
	if vDupLeaks.Load() != 0 || aDupLeaks.Load() != 0 {
		t.Fatalf("SRTP duplicate leaks: video=%d audio=%d (must be 0)", vDupLeaks.Load(), aDupLeaks.Load())
	}

	vMu.Lock()
	vGot := len(vDelivered)
	for id, got := range vDelivered {
		if !bytes.Equal(got, expectedVideo[id]) {
			t.Fatalf("video pkt %d byte mismatch!", id)
		}
	}
	vMu.Unlock()

	aMu.Lock()
	aGot := len(aDelivered)
	for id, got := range aDelivered {
		if !bytes.Equal(got, expectedAudio[id]) {
			t.Fatalf("audio pkt %d byte mismatch!", id)
		}
	}
	aMu.Unlock()

	vRxM := videoRx.Metrics()
	aRxM := audioRx.Metrics()
	active, sid, gen, vTxM, aTxM := daemon.ActiveSessionStats()
	if !active || sid != sessionID || gen != 1 || vTxM == nil || aTxM == nil {
		t.Fatalf("unexpected daemon ActiveSessionStats: active=%v sid=0x%x gen=%d", active, sid, gen)
	}

	t.Logf("[oss-relayd e2e] video=%d/%d (fecRec=%d rtxRec=%d rtcp=%d firCancel=%d) | audio=%d/%d (rtxRec=%d rtcp=%d)",
		vGot, totalVideoPkts, vRxM.FECRecovered, vRxM.RTXRecovered, vRTCPCount.Load(), vTxM.FIRCancellations,
		aGot, totalAudioPkts, aRxM.RTXRecovered, aRTCPCount.Load())

	if vGot < totalVideoPkts*96/100 {
		t.Fatalf("video delivery too low under 8%% loss: %d/%d", vGot, totalVideoPkts)
	}
	if aGot < totalAudioPkts*95/100 {
		t.Fatalf("audio delivery too low under 8%% loss: %d/%d", aGot, totalAudioPkts)
	}
	if vRTCPCount.Load() == 0 {
		t.Fatal("expected downlink video SRTCP packets to arrive with isRTCP=true")
	}

	// Verify mock ScreensharingAgent received client uplink RR and strictly 1 copy of FIR!
	var gotRR, gotFIRCount int
	close(videoUplinks)
	for u := range videoUplinks {
		if bytes.Equal(u, clientVideoRR) {
			gotRR++
		}
		if bytes.Equal(u, clientFIR) {
			gotFIRCount++
		}
	}
	if gotRR != 1 || gotFIRCount != 1 {
		t.Fatalf("expected agentVideoConn to receive RR=1 and deduplicated FIR=1, got RR=%d FIR=%d", gotRR, gotFIRCount)
	}
	var gotAudioRR int
	close(audioUplinks)
	for u := range audioUplinks {
		if bytes.Equal(u, clientAudioRR) {
			gotAudioRR++
		}
	}
	if gotAudioRR != 1 {
		t.Fatalf("expected agentAudioConn to receive Audio RR=1, got %d", gotAudioRR)
	}

	// 10. Stale generation (<= 1) must be rejected WITHOUT closing gen=1.
	if _, err := ctrlCli.Announce(context.Background(), daemon.ControlAddr().String(), relay.AnnounceRequest{
		SessionToken: "stale-client",
		SessionID:    0x99999999,
		Generation:   1,
		Mode:         relay.ModePhase2FECRTX,
		Ports:        announcedPorts,
	}); err == nil {
		t.Fatal("expected stale generation=1 to be rejected")
	}

	// 11. Session replacement with higher generation=2 cleanly rebinds the EXACT SAME ports!
	ctrlSess2, resp2, err := ctrlCli.OpenSession(context.Background(), daemon.ControlAddr().String(), relay.AnnounceRequest{
		SessionToken: "ios-client-session-2",
		SessionID:    sessionID + 1,
		Generation:   2,
		Mode:         relay.ModePhase2FECRTX,
		Ports:        announcedPorts,
	})
	if err != nil {
		t.Fatalf("session replacement gen=2 failed (port reuse must work cleanly): %v", err)
	}
	if resp2.Generation != 2 {
		t.Fatalf("expected gen=2, got %d", resp2.Generation)
	}

	// Closing ctrlSess2 must tear down daemon active bindings immediately!
	_ = ctrlSess2.Close()
	deadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(deadline) {
		isActive, _, _, _, _ := daemon.ActiveSessionStats()
		if !isActive {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if isActive, _, _, _, _ := daemon.ActiveSessionStats(); isActive {
		t.Fatal("expected daemon session to tear down on control disconnect")
	}
}

func TestDaemonRefreshesLocalSrcIPOnEADDRNOTAVAIL(t *testing.T) {
	if _, _, err := DiscoverLocalSourceIP(""); err != nil {
		t.Skipf("skipping EADDRNOTAVAIL refresh test (no active non-loopback IPv4 interface): %v", err)
	}

	// Mock local RFB upstream on 127.0.0.1:0.
	rfbLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("mock rfb listen: %v", err)
	}
	defer rfbLn.Close()

	peerIPCh := make(chan netip.Addr, 2)
	go func() {
		for {
			conn, err := rfbLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				if ta, ok := c.RemoteAddr().(*net.TCPAddr); ok {
					if ip, ok := netip.AddrFromSlice(ta.IP); ok {
						peerIPCh <- ip.Unmap()
					}
				}
				_, _ = c.Write([]byte("RFB 003.889\n"))
				_, _ = io.Copy(io.Discard, c)
			}(conn)
		}
	}()

	psk, err := GeneratePSKHex()
	if err != nil {
		t.Fatalf("GeneratePSKHex: %v", err)
	}
	daemon, err := NewDaemon(Config{
		RFBListen:      "127.0.0.1:0",
		RFBUpstream:    rfbLn.Addr().String(),
		ControlListen:  "127.0.0.1:0",
		VideoListen:    "127.0.0.1:0",
		AudioListen:    "127.0.0.1:0",
		PSK:            []byte(psk),
		DefaultMode:    relay.ModePhase2FECRTX,
		MaxPayloadSize: relay.DefaultTunnelMaxPayloadSize,
		Logger:         log.New(io.Discard, "", 0),
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	validIP := daemon.LocalSrcIP()
	validIface := daemon.LocalSrcIface()
	staleIP := netip.MustParseAddr("192.0.2.99") // RFC 5737 TEST-NET-1: guaranteed EADDRNOTAVAIL on bind

	var discoverCalls atomic.Int32
	daemon.discoverSrcFn = func(string) (netip.Addr, string, error) {
		discoverCalls.Add(1)
		return validIP, validIface, nil
	}

	daemon.Start()
	defer daemon.Close()

	// 1. proxyRFBConn hits EADDRNOTAVAIL on staleIP, refreshes localSrcIP, and retries cleanly.
	daemon.localSrcMu.Lock()
	daemon.localSrcIP = staleIP
	daemon.localSrcIface = "en0-stale"
	daemon.localSrcMu.Unlock()

	rfbClient, err := net.DialTimeout("tcp4", daemon.RFBAddr().String(), 3*time.Second)
	if err != nil {
		t.Fatalf("dial rfb proxy: %v", err)
	}
	_ = rfbClient.SetDeadline(time.Now().Add(3 * time.Second))
	var banner [12]byte
	if _, err := io.ReadFull(rfbClient, banner[:]); err != nil {
		t.Fatalf("expected proxyRFBConn to recover after EADDRNOTAVAIL refresh, got: %v", err)
	}
	_ = rfbClient.Close()
	if string(banner[:]) != "RFB 003.889\n" {
		t.Fatalf("unexpected banner: %q", string(banner[:]))
	}
	if got := discoverCalls.Load(); got != 1 {
		t.Fatalf("discoverCalls after RFB recovery = %d, want 1", got)
	}
	if got := daemon.LocalSrcIP(); got != validIP {
		t.Fatalf("daemon.LocalSrcIP() = %s, want refreshed %s", got, validIP)
	}
	select {
	case seenIP := <-peerIPCh:
		if seenIP != validIP {
			t.Fatalf("upstream saw peer IP %s, want %s", seenIP, validIP)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for upstream peer IP")
	}

	// 2. bindAndAttachLocalLeg hits EADDRNOTAVAIL on staleIP, refreshes localSrcIP, and binds UDP leg.
	daemon.localSrcMu.Lock()
	daemon.localSrcIP = staleIP
	daemon.localSrcIface = "en0-stale"
	daemon.localSrcMu.Unlock()

	agentVideoConn, videoPort := allocUnprivilegedLoopbackUDP(t)
	defer agentVideoConn.Close()
	agentAudioConn, audioPort := allocUnprivilegedLoopbackUDP(t)
	defer agentAudioConn.Close()

	ctrlCli, err := relay.NewControlClient([]byte(psk))
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	ctrlSess, resp, err := ctrlCli.OpenSession(context.Background(), daemon.ControlAddr().String(), relay.AnnounceRequest{
		SessionToken: "refresh-test",
		SessionID:    0x77112233,
		Generation:   1,
		Mode:         relay.ModePhase2FECRTX,
		Ports: relay.RelayPorts{
			Video: relay.RelayPortSpec{Port: videoPort, Enabled: true},
			Audio: relay.RelayPortSpec{Port: audioPort, Enabled: true},
		},
	})
	if err != nil {
		t.Fatalf("expected OpenSession local leg bind to recover after EADDRNOTAVAIL refresh, got: %v", err)
	}
	_ = ctrlSess.Close()
	if !resp.Accepted {
		t.Fatalf("expected Accepted response, got %+v", resp)
	}
	if got := discoverCalls.Load(); got != 2 {
		t.Fatalf("discoverCalls after UDP leg recovery = %d, want 2", got)
	}
	if got := daemon.LocalSrcIP(); got != validIP {
		t.Fatalf("daemon.LocalSrcIP() = %s, want refreshed %s", got, validIP)
	}

	// 3. When --local-src is explicitly pinned (cfg.LocalSrcIP != ""), EADDRNOTAVAIL must NOT auto-refresh.
	daemon.cfg.LocalSrcIP = staleIP.String()
	daemon.localSrcMu.Lock()
	daemon.localSrcIP = staleIP
	daemon.localSrcMu.Unlock()

	if _, _, err := ctrlCli.OpenSession(context.Background(), daemon.ControlAddr().String(), relay.AnnounceRequest{
		SessionToken: "pinned-test",
		SessionID:    0x77112234,
		Generation:   2,
		Mode:         relay.ModePhase2FECRTX,
		Ports: relay.RelayPorts{
			Video: relay.RelayPortSpec{Port: videoPort, Enabled: true},
		},
	}); err == nil {
		t.Fatal("expected OpenSession to fail when pinned --local-src IP is unavailable")
	}
	if got := discoverCalls.Load(); got != 2 {
		t.Fatalf("expected no refresh when cfg.LocalSrcIP is explicitly set, discoverCalls = %d, want 2", got)
	}
}

func TestEffectiveMaxPayloadForPeer(t *testing.T) {
	tests := []struct {
		name       string
		peerIP     net.IP
		configured int
		want       int
	}{
		{name: "Tailscale IPv4 capped at 1180B", peerIP: net.ParseIP("100.80.12.34"), configured: 1360, want: 1180},
		{name: "Tailscale IPv4 respects lower configured", peerIP: net.ParseIP("100.80.12.34"), configured: 1080, want: 1080},
		{name: "Tailscale IPv6 capped at 1180B", peerIP: net.ParseIP("fd7a:115c:a1e0::42"), configured: 1360, want: 1180},
		{name: "Tailscale IPv6 respects lower configured", peerIP: net.ParseIP("fd7a:115c:a1e0::42"), configured: 1080, want: 1080},
		{name: "LAN/SNAT IPv4 capped at universal 1180B", peerIP: net.ParseIP("192.168.1.50"), configured: 1360, want: 1180},
		{name: "LAN IPv6 capped at universal 1180B", peerIP: net.ParseIP("fe80::1"), configured: 1360, want: 1180},
		{name: "loopback keeps configured", peerIP: net.ParseIP("127.0.0.1"), configured: 1360, want: 1360},
		{name: "nil peer capped at universal 1180B", peerIP: nil, configured: 1360, want: 1180},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := effectiveMaxPayloadForPeer(tc.peerIP, tc.configured); got != tc.want {
				t.Fatalf("effectiveMaxPayloadForPeer(%v, %d) = %d, want %d", tc.peerIP, tc.configured, got, tc.want)
			}
		})
	}
}

func TestFlightRecorderDumpCooldownAndDegrade(t *testing.T) {
	dir := t.TempDir()
	mgr := newFlightRecorderManager(dir, 500*time.Millisecond, log.New(io.Discard, "", 0))
	defer mgr.Close()

	path1, err := mgr.Dump("test")
	if err != nil {
		t.Fatalf("first Dump failed: %v", err)
	}
	if path1 == "" {
		t.Fatal("expected non-empty trace dump path")
	}
	info, err := os.Stat(path1)
	if err != nil || info.Size() == 0 {
		t.Fatalf("expected non-empty trace file at %s (info=%v err=%v)", path1, info, err)
	}

	// Second dump within cooldown must be skipped cleanly without error.
	path2, err := mgr.Dump("test-cooldown")
	if err != nil || path2 != "" {
		t.Fatalf("expected cooldown skip, got path=%q err=%v", path2, err)
	}

	// Unwritable path degrades with error instead of panicking.
	blockingFile := filepath.Join(dir, "not-a-dir")
	if err := os.WriteFile(blockingFile, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	mgr.mu.Lock()
	mgr.dumpDir = filepath.Join(blockingFile, "sub")
	mgr.lastDump = time.Time{}
	mgr.mu.Unlock()
	if _, err := mgr.Dump("test-unwritable"); err == nil {
		t.Fatal("expected error when dump directory cannot be created")
	}

	mgr.Close()
	// Repeated Close and post-Close Dump must be safe no-ops.
	mgr.Close()
	if path3, err := mgr.Dump("after-close"); err != nil || path3 != "" {
		t.Fatalf("post-Close Dump = (%q, %v), want (\"\", nil)", path3, err)
	}
}

func TestDaemonProactiveNetworkChangeRefresh(t *testing.T) {
	if _, _, err := DiscoverLocalSourceIP(""); err != nil {
		t.Skipf("no active non-loopback IPv4 interface: %v", err)
	}
	psk, err := GeneratePSKHex()
	if err != nil {
		t.Fatalf("GeneratePSKHex: %v", err)
	}
	d, err := NewDaemon(Config{
		RFBListen:     "127.0.0.1:0",
		RFBUpstream:   "127.0.0.1:5900",
		ControlListen: "127.0.0.1:0",
		VideoListen:   "127.0.0.1:0",
		AudioListen:   "127.0.0.1:0",
		PSK:           []byte(psk),
		Logger:        log.New(io.Discard, "", 0),
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	nextIP := netip.MustParseAddr("192.0.2.55")
	d.discoverSrcFn = func(string) (netip.Addr, string, error) {
		return nextIP, "en7", nil
	}
	d.refreshLocalSrcIPOnNetworkChange()
	if got := d.LocalSrcIP(); got != nextIP {
		t.Fatalf("LocalSrcIP() = %s, want %s", got, nextIP)
	}
	if got := d.LocalSrcIface(); got != "en7" {
		t.Fatalf("LocalSrcIface() = %q, want en7", got)
	}

	// Explicit --local-src override must not be overwritten on network change.
	d.cfg.LocalSrcIP = nextIP.String()
	d.discoverSrcFn = func(string) (netip.Addr, string, error) {
		return netip.MustParseAddr("192.0.2.99"), "en8", nil
	}
	d.refreshLocalSrcIPOnNetworkChange()
	if got := d.LocalSrcIP(); got != nextIP {
		t.Fatalf("pinned LocalSrcIP was overwritten: got %s want %s", got, nextIP)
	}
}
