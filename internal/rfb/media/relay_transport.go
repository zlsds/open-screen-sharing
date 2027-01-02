package media

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"net"
	"net/netip"
	"os"
	"sync"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
	E "github.com/sagernet/sing/common/exceptions"
)

const (
	defaultRelayControlPort    = 5902
	defaultRelayVideoPort      = 5903
	defaultRelayAudioPort      = 5904
	defaultRelayConnectTimeout = 3 * time.Second

	relayInboxCapacity      = 2048
	relayElevatedMinFloor   = 22 * time.Millisecond
	relayElevatedMaxFloor   = 45 * time.Millisecond
	relayCongestionMinFloor = 45 * time.Millisecond
	relayCongestionMaxFloor = 120 * time.Millisecond
	relaySevereQueueFloor   = 75 * time.Millisecond
)

// RelayConfig configures optional Plan A anti-loss relay transport (oss-relayd).
// When Enabled is false or PSK is empty, Stream uses direct UDP legs unchanged.
type RelayConfig struct {
	Enabled        bool
	RFBProxied     bool             // True when RFB TCP is proxied via :5901; forbids dead direct-UDP fallback
	ControlPort    int              // default 5902
	VideoPort      int              // default 5903
	AudioPort      int              // default 5904
	PSK            []byte           // 32-byte key (decoded from 64-char hex)
	Mode           relay.TunnelMode // default relay.ModePhase2FECRTX
	ConnectTimeout time.Duration    // default 3s
}

func (c RelayConfig) active() bool {
	return c.Enabled && len(c.PSK) > 0
}

func (c RelayConfig) normalized() RelayConfig {
	out := c
	if out.ControlPort <= 0 {
		out.ControlPort = defaultRelayControlPort
	}
	if out.VideoPort <= 0 {
		out.VideoPort = defaultRelayVideoPort
	}
	if out.AudioPort <= 0 {
		out.AudioPort = defaultRelayAudioPort
	}
	if out.Mode == 0 {
		out.Mode = relay.ModePhase2FECRTX
	}
	if out.ConnectTimeout <= 0 {
		out.ConnectTimeout = defaultRelayConnectTimeout
	}
	return out
}

type relayPacket struct {
	data      []byte
	recovered bool
	isRTCP    bool
}

type relayLegInbox struct {
	ch    chan relayPacket
	wake  chan struct{}
	done  <-chan struct{}
	timer *time.Timer
}

func newRelayLegInbox(done <-chan struct{}) *relayLegInbox {
	return &relayLegInbox{
		ch:   make(chan relayPacket, relayInboxCapacity),
		wake: make(chan struct{}, 1),
		done: done,
	}
}

var relayPayloadPool = sync.Pool{
	New: func() any {
		return new([relay.MaxPayloadSize]byte)
	},
}

func allocRelayPayload(n int) []byte {
	if n <= relay.MaxPayloadSize {
		bp := relayPayloadPool.Get().(*[relay.MaxPayloadSize]byte)
		return bp[:n]
	}
	return make([]byte, n)
}

func recycleRelayPayload(b []byte) {
	if cap(b) == relay.MaxPayloadSize {
		relayPayloadPool.Put((*[relay.MaxPayloadSize]byte)(b[:relay.MaxPayloadSize]))
	}
}

func (b *relayLegInbox) push(payload []byte, recovered bool, isRTCP bool) {
	select {
	case <-b.done:
		recycleRelayPayload(payload)
		return
	default:
	}
	select {
	case b.ch <- relayPacket{data: payload, recovered: recovered, isRTCP: isRTCP}:
	case <-b.done:
		recycleRelayPayload(payload)
	default:
		// Non-blocking drop under extreme downstream stall so ReceiverRelay's
		// delivery goroutine never stalls or deadlocks teardown.
		recycleRelayPayload(payload)
	}
}

func (b *relayLegInbox) wakeRead() {
	select {
	case b.wake <- struct{}{}:
	default:
	}
}

func (b *relayLegInbox) drainReady(maxBatch int, dst []relayPacket) []relayPacket {
	for len(dst) < maxBatch {
		select {
		case pkt := <-b.ch:
			dst = append(dst, pkt)
		default:
			return dst
		}
	}
	return dst
}

func (b *relayLegInbox) readBatch(deadline time.Time, maxBatch int, dst []relayPacket) ([]relayPacket, error) {
	select {
	case <-b.done:
		return nil, os.ErrClosed
	default:
	}

	// Fast path: drain any already-queued packets without setting a timer.
	if dst = b.drainReady(maxBatch, dst); len(dst) > 0 {
		return dst, nil
	}

	var timerC <-chan time.Time
	if !deadline.IsZero() {
		wait := time.Until(deadline)
		if wait <= 0 {
			// Check wake/done once before reporting deadline exceeded.
			select {
			case <-b.done:
				return nil, os.ErrClosed
			case <-b.wake:
				return b.drainReady(maxBatch, dst), nil
			case pkt := <-b.ch:
				dst = append(dst, pkt)
				return b.drainReady(maxBatch, dst), nil
			default:
				return nil, os.ErrDeadlineExceeded
			}
		}
		if b.timer == nil {
			b.timer = time.NewTimer(wait)
		} else {
			if !b.timer.Stop() {
				select {
				case <-b.timer.C:
				default:
				}
			}
			b.timer.Reset(wait)
		}
		timerC = b.timer.C
	}

	select {
	case <-b.done:
		return nil, os.ErrClosed
	case <-b.wake:
		return b.drainReady(maxBatch, dst), nil
	case pkt := <-b.ch:
		dst = append(dst, pkt)
		return b.drainReady(maxBatch, dst), nil
	case <-timerC:
		return nil, os.ErrDeadlineExceeded
	}
}

func (b *relayLegInbox) release() {
	if b.timer != nil {
		b.timer.Stop()
	}
}

type relayTransport struct {
	control   *relay.ControlSession
	video     *relay.ReceiverRelay
	audio     *relay.ReceiverRelay
	sessionID uint32
	ports     Ports
	closeOnce sync.Once
}

func (t *relayTransport) Close() error {
	t.closeOnce.Do(func() {
		if t.video != nil {
			_ = t.video.Close()
		}
		if t.audio != nil {
			_ = t.audio.Close()
		}
		if t.control != nil {
			_ = t.control.Close()
		}
	})
	return nil
}

func (t *relayTransport) ControlDone() <-chan struct{} {
	if t == nil || t.control == nil {
		return nil
	}
	return t.control.Done()
}

func (t *relayTransport) ControlClosed() bool {
	done := t.ControlDone()
	if done == nil {
		return false
	}
	select {
	case <-done:
		return true
	default:
		return false
	}
}

func (t *relayTransport) stats() (fecRecovered, rtxRecovered, dupBlocked uint64) {
	if t == nil {
		return 0, 0, 0
	}
	if t.video != nil {
		fec, rtx, dup := t.video.RecoveryCounters()
		fecRecovered += fec
		rtxRecovered += rtx
		dupBlocked += dup
	}
	if t.audio != nil {
		fec, rtx, dup := t.audio.RecoveryCounters()
		fecRecovered += fec
		rtxRecovered += rtx
		dupBlocked += dup
	}
	return fecRecovered, rtxRecovered, dupBlocked
}

func (t *relayTransport) physicalCongestionFloor() time.Duration {
	floor, _, _ := t.physicalCongestionSignal()
	return floor
}

func (t *relayTransport) physicalCongestionSignal() (owrdFloor time.Duration, advisoryBurstFloor uint32, active bool) {
	if t == nil || t.video == nil {
		return 0, 0, false
	}
	rctl := t.video.RCTL()
	return mapRelayCongestionToRCTL(rctl.CongestionSignal(), rctl.PhysicalOWRD())
}

func mapRelayCongestionToRCTL(level relay.CongestionState, physOWRD time.Duration) (owrdFloor time.Duration, advisoryBurstFloor uint32, active bool) {
	switch {
	case level >= relay.CongestionActive:
		floor := physOWRD
		if floor < relayCongestionMinFloor {
			floor = relayCongestionMinFloor
		}
		if floor > relayCongestionMaxFloor {
			floor = relayCongestionMaxFloor
		}
		burst := uint32(2)
		if physOWRD >= relaySevereQueueFloor {
			burst = 3
		}
		return floor, burst, true
	case level == relay.CongestionElevated:
		floor := physOWRD
		if floor < relayElevatedMinFloor {
			floor = relayElevatedMinFloor
		}
		if floor > relayElevatedMaxFloor {
			floor = relayElevatedMaxFloor
		}
		return floor, 1, false
	default:
		return 0, 0, false
	}
}

func relayPortsFromMedia(ports *Ports) relay.RelayPorts {
	return relay.RelayPorts{
		Audio: relay.RelayPortSpec{
			Port:    ports.Audio.Port,
			Enabled: ports.Audio.Enabled && ports.Audio.Port != 0,
			HDR:     ports.Audio.HDR,
		},
		Video: relay.RelayPortSpec{
			Port:    ports.Video.Port,
			Enabled: ports.Video.Enabled && ports.Video.Port != 0,
			HDR:     ports.Video.HDR,
		},
		Video2: relay.RelayPortSpec{
			Port:    ports.Video2.Port,
			Enabled: ports.Video2.Enabled && ports.Video2.Port != 0,
			HDR:     ports.Video2.HDR,
		},
	}
}

func relaySessionToken(offer *Offer) string {
	if offer != nil {
		return uuidString(offer.sessionID)
	}
	var raw [16]byte
	_, _ = rand.Read(raw[:])
	return hex.EncodeToString(raw[:])
}

func (s *Stream) openRelayTransport(cfg RelayConfig, ports *Ports) (*relayTransport, *leg, *leg, error) {
	videoInbox := newRelayLegInbox(s.done)
	var audioInbox *relayLegInbox
	if ports.Audio.Enabled && ports.Audio.Port != 0 {
		audioInbox = newRelayLegInbox(s.done)
	}
	transport, err := s.dialRelayTransport(cfg, ports, videoInbox, audioInbox)
	if err != nil {
		return nil, nil, nil, err
	}

	offer := s.config.Offer
	videoLeg := &leg{
		relay:       transport.video,
		relayLeg:    relay.LegVideo1,
		relayInbox:  videoInbox,
		localSSRC:   offer.videoSSRC,
		srtp:        newSRTPReceiver(offer.videoReceive[:]),
		reports:     newSRTCPReceiver(offer.videoReceive[:]),
		sender:      newSRTCPSender(offer.videoSend[:]),
		sources:     make(map[uint32]*receptionStats),
		lastHeardAt: time.Now(),
	}
	var audioLeg *leg
	if transport.audio != nil {
		audioLeg = &leg{
			relay:       transport.audio,
			relayLeg:    relay.LegAudio,
			relayInbox:  audioInbox,
			localSSRC:   offer.audioSSRC,
			srtp:        newSRTPReceiver(offer.audioReceive[:]),
			reports:     newSRTCPReceiver(offer.audioReceive[:]),
			sender:      newSRTCPSender(offer.audioSend[:]),
			sources:     make(map[uint32]*receptionStats),
			lastHeardAt: time.Now(),
		}
	}
	return transport, videoLeg, audioLeg, nil
}

func (s *Stream) dialRelayTransport(cfg RelayConfig, ports *Ports, videoInbox, audioInbox *relayLegInbox) (*relayTransport, error) {
	cfg = cfg.normalized()
	remote := s.config.Remote.Unmap()
	if !remote.IsValid() {
		return nil, E.New("media: invalid remote address for plan-a relay")
	}

	ctrlClient, err := relay.NewControlClient(cfg.PSK)
	if err != nil {
		return nil, err
	}
	ctrlClient.DialContext = func(ctx context.Context, _ string, addr string) (net.Conn, error) {
		return dialRelayControlTCP(ctx, s.config.Local, remote, addr)
	}

	// Open unconnected local UDP sockets with Darwin AC_VI / AC_VO QoS before
	// OpenSession so we can advertise ClientUDPAddr / ClientAudioUDPAddr for
	// zero-wait peer binding on non-NAT LAN/Tailscale links.
	videoConn, err := listenRelayUDP(s.config.Local, remote, videoReceiveBuffer, false)
	if err != nil {
		return nil, E.Cause(err, "open relay video UDP socket")
	}
	var audioConn *net.UDPConn
	wantAudio := ports.Audio.Enabled && ports.Audio.Port != 0 && audioInbox != nil
	if wantAudio {
		audioConn, err = listenRelayUDP(s.config.Local, remote, audioReceiveBuffer, true)
		if err != nil {
			_ = videoConn.Close()
			return nil, E.Cause(err, "open relay audio UDP socket")
		}
	}

	closeSockets := func() {
		if videoConn != nil {
			_ = videoConn.Close()
		}
		if audioConn != nil {
			_ = audioConn.Close()
		}
	}

	sessionID := randomSSRC()
	req := relay.AnnounceRequest{
		SessionToken:  relaySessionToken(s.config.Offer),
		SessionID:     sessionID,
		Mode:          cfg.Mode,
		Ports:         relayPortsFromMedia(ports),
		ClientUDPAddr: videoConn.LocalAddr().String(),
	}
	if audioConn != nil {
		req.ClientAudioUDPAddr = audioConn.LocalAddr().String()
	}

	ctx, cancel := context.WithTimeout(context.Background(), cfg.ConnectTimeout)
	stopCancel := make(chan struct{})
	go func() {
		select {
		case <-s.done:
			cancel()
		case <-stopCancel:
		}
	}()

	controlAddr := netip.AddrPortFrom(remote, uint16(cfg.ControlPort)).String()
	ctrlSess, resp, err := ctrlClient.OpenSession(ctx, controlAddr, req)
	close(stopCancel)
	cancel()
	if err != nil {
		closeSockets()
		return nil, err
	}

	videoPort := cfg.VideoPort
	if resp.RelayUDPPort > 0 {
		videoPort = int(resp.RelayUDPPort)
	}
	audioPort := cfg.AudioPort
	if resp.RelayAudioUDPPort > 0 {
		audioPort = int(resp.RelayAudioUDPPort)
	}
	effectiveMode := cfg.Mode
	if resp.Mode <= relay.ModePhase2FECRTX && resp.Mode != 0 {
		effectiveMode = resp.Mode
	}

	remoteIP := net.IP(remote.AsSlice())
	if videoInbox == nil {
		videoInbox = newRelayLegInbox(s.done)
	}
	videoRelay, err := relay.NewReceiverRelay(relay.ReceiverConfig{
		SessionID:      sessionID,
		Mode:           effectiveMode,
		Conn:           videoConn,
		KeepConnOpen:   false,
		SenderAddr:     &net.UDPAddr{IP: remoteIP, Port: videoPort, Zone: remote.Zone()},
		AllowedPeerIP:  remoteIP,
		MaxPayloadSize: resp.MaxPayloadSize,
		AllocPayload:   allocRelayPayload,
		OnDeliver: func(_ relay.LegID, payload []byte, recovered bool, isRTCP bool) {
			videoInbox.push(payload, recovered, isRTCP)
		},
	})
	if err != nil {
		_ = ctrlSess.Close()
		closeSockets()
		return nil, E.Cause(err, "start video ReceiverRelay")
	}
	videoConn = nil // owned by videoRelay now

	var audioRelay *relay.ReceiverRelay
	if wantAudio && audioConn != nil {
		audioRelay, err = relay.NewReceiverRelay(relay.ReceiverConfig{
			SessionID:      sessionID,
			Mode:           effectiveMode,
			Conn:           audioConn,
			KeepConnOpen:   false,
			SenderAddr:     &net.UDPAddr{IP: remoteIP, Port: audioPort, Zone: remote.Zone()},
			AllowedPeerIP:  remoteIP,
			MaxPayloadSize: resp.MaxPayloadSize,
			AllocPayload:   allocRelayPayload,
			OnDeliver: func(_ relay.LegID, payload []byte, recovered bool, isRTCP bool) {
				audioInbox.push(payload, recovered, isRTCP)
			},
		})
		if err != nil {
			_ = videoRelay.Close()
			_ = ctrlSess.Close()
			_ = audioConn.Close()
			return nil, E.Cause(err, "start audio ReceiverRelay")
		}
		audioConn = nil // owned by audioRelay now
	}

	return &relayTransport{
		control:   ctrlSess,
		video:     videoRelay,
		audio:     audioRelay,
		sessionID: sessionID,
		ports:     *ports,
	}, nil
}
