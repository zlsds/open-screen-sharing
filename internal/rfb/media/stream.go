package media

import (
	"errors"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
	"github.com/nekohasekai/open-screen-sharing/internal/udpbatch"

	E "github.com/sagernet/sing/common/exceptions"
)

const (
	videoReceiveBuffer = 8 << 20
	audioReceiveBuffer = 256 << 10
	// AVConference startFeedbackSource sets a 50,000,000 ns timer interval
	// (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID
	// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// -[VCVideoStreamRateAdaptationFeedbackOnly startFeedbackSource] 0x1c1189bf0..0x1c1189c00;
	// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
	// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// -[VCVideoStreamRateAdaptationFeedbackOnly startFeedbackSource] 0x1c0806298..0x1c08062a8).
	rateFeedbackInterval  = 50 * time.Millisecond
	wifiKeepaliveInterval = 150 * time.Millisecond
	reportInterval        = time.Second
	// AVConference GetNextFrame repeats packet-loss refresh requests after
	// 0.25 s; DecoderRequestKeyFrame independently handles decoder failures
	// (26A434 AVConference, _VideoPacketBuffer_GetNextFrame
	// 0x1c0f30b0c..0x1c0f30b70, __VideoReceiver_DecoderRequestKeyFrame
	// 0x1c0f51200).
	keyframeInterval               = 250 * time.Millisecond
	maxKeyframeInterval            = time.Second
	maxConsecutiveKeyframeInterval = 1200 * time.Millisecond
	owrdTrendSampleInterval        = 200 * time.Millisecond
	owrdTrendResetInterval         = 2 * time.Second
	owrdFreshnessWindow            = 2 * time.Second
	audioLANRTTThreshold           = 15 * time.Millisecond
	owrdRisingMinDelay             = 45 * time.Millisecond
	owrdRisingMinDelta             = 12 * time.Millisecond
	owrdFallingTolerance           = 2 * time.Millisecond
	firHoldoffActivePacketWindow   = 250 * time.Millisecond
	firHoldoffMaxElapsed           = 1800 * time.Millisecond
	firHoldoffMaxExtra             = 150 * time.Millisecond
	receiveTick         = 10 * time.Millisecond
	idleReceiveTick     = 100 * time.Millisecond
	calmIdleReceiveTick = 500 * time.Millisecond
	// RTP/RTCP video and audio datagrams fit well within a 4 KB cache-friendly slot
	// (standard 1500 MTU + VLAN/VPN/tunnel overhead). With 128-packet batches, the
	// contiguous recvmsg_x slab is 512 KB (16x smaller stride than 64 KB) and drains
	// an entire 60 Mbps frame in one syscall without thrashing L1/DTLB.
	maxDatagram               = 4096
	readBatchSize             = 128
	audioBatchSize            = 8
	videoDeliveryQueueSize    = 32
	oversizedDropWarnInterval = 5 * time.Second

	drainQuiet   = 150 * time.Millisecond
	drainMinimum = 250 * time.Millisecond
	drainLimit   = time.Second

	// On kCGSDisplayWillReconfigure the Agent releases its media sender, whose sockets only
	// avconferenced holds, before the daemon announces the ports again in the first
	// SendFrameBuffer after DisplayChangeFinished. The Agent waits at most 90 ticks for the
	// reconfiguration and the daemon holds framebuffer updates for at most 90 ticks, 1440 ms
	// (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434, UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3,
	// DisplayReconfigureNotificationHandler 0x100024208..0x100024290,
	// createAVCVideoStreamWithRemoteAddress: 0x100009db0..0x100009db8,
	// WaitForDisplayReconfigureToFinish 0x10003e2b4..0x10003e354; screensharingd 756.36.5.2,
	// macOS 27.0.1 26A434, UUID 44908B06-F788-3822-ABC4-2285001F6A8D,
	// SendFrameBuffer 0x100021f1c..0x100021f40, 0x100023a14..0x100023a94).
	restartLimit            = 3 * time.Second
	restartReconfigureLimit = 5 * time.Second

	senderReportSilenceLimit = 10 * time.Second
	restartAttempts          = 2
	transientUDPDeadline     = 5 * time.Second
)

var ErrStreamSilent = E.New("media: the server stopped sending media and did not resume")

// Send up to 3 rapid startup RTCP Receiver Reports (0ms, +100ms, +250ms) while
// no video packet has arrived yet so NAT/SNAT pinholes survive single-packet loss.
var startupReportDelays = [...]time.Duration{
	100 * time.Millisecond,
	250 * time.Millisecond,
}

type StreamConfig struct {
	Offer     *Offer
	Remote    netip.Addr
	Local     netip.Addr
	Sink      Sink
	Logger    *slog.Logger
	Restart   func() bool
	RoundTrip func() (time.Duration, bool)
	Relay     RelayConfig
}

type StreamStats struct {
	VideoPackets             uint64
	VideoPacketsExpected     uint64
	VideoBytes               uint64
	AudioBytes               uint64
	AudioLosses              uint64
	AudioLatePackets         uint64
	VideoAccessUnitsReceived uint64
	VideoAccessUnits         uint64
	VideoFrames              uint64
	VideoLosses              uint64
	VideoLatePackets         uint64
	VideoPlayoutDelay        time.Duration
	AuthFailures             uint64
	KeyframeRequests         uint64
	SenderReports            uint64
	OneWayDelay              time.Duration
	RelayActive              bool
	RelayFECRecovered        uint64
	RelayRTXRecovered        uint64
	RelayDupBlocked          uint64
	Ports                    Ports
	Answer                   Answer
}

type Stream struct {
	config            StreamConfig
	logger            *slog.Logger
	epoch             time.Time
	transientDeadline time.Duration

	access       sync.Mutex
	ports        *Ports
	answer       *Answer
	latestAnswer atomic.Pointer[Answer]
	video        *leg
	audio        *leg
	relay        *relayTransport
	relayAtomic  atomic.Pointer[relayTransport]
	stopOnce     sync.Once
	done         chan struct{}
	wg           sync.WaitGroup
	keyframe     chan struct{}
	ltrCh        chan struct{}
	pendingLTR   atomic.Uint64
	reportWake   chan struct{}
	reportReset  atomic.Bool
	rateWake     chan struct{}
	rateIdle     bool

	rate                     rateFeedback
	owrd                     atomic.Int64
	owrdUpdatedAt            atomic.Int64
	rttNanos                 atomic.Int64
	nextKeyframeAt           atomic.Int64
	nextKeyframeActiveAt     atomic.Int64
	feedbackTicks            atomic.Uint64
	owrdPrev                 time.Duration
	owrdWindowStart          time.Duration
	owrdWindowMax            time.Duration
	owrdSampledAt            time.Time
	rtt                      time.Duration
	lastVideoPacket          time.Time
	firstKeyframeRequest     time.Time
	lastKeyframeRequest      time.Time
	consecutiveFIRs          int
	refusedAt                time.Time
	refusedPending           atomic.Bool
	answeredAt               time.Time
	restartedAt              time.Time
	restarts                 int
	restartExpected          bool
	restartExpectedAt        time.Time
	displaysAsleep           bool
	stats                    StreamStats
	videoPackets             atomic.Uint64
	videoPacketsExpected     atomic.Uint64
	videoBytes               atomic.Uint64
	videoAccessUnitsReceived atomic.Uint64
	videoAccessUnits         atomic.Uint64
	videoFrames              atomic.Uint64
	videoLosses              atomic.Uint64
	videoLatePackets         atomic.Uint64
	videoPlayoutDelay        atomic.Int64
	audioBytes               atomic.Uint64
	audioAuthFailures        atomic.Uint64
	audioLosses              atomic.Uint64
	audioLatePackets         atomic.Uint64
	feedbackRTCP             []byte
}

type legSourceSlot struct {
	ssrc   uint32
	source *receptionStats
}

type leg struct {
	conn               *net.UDPConn
	reader             udpbatch.Reader
	relay              *relay.ReceiverRelay
	relayLeg           relay.LegID
	relayInbox         *relayLegInbox
	localSSRC          uint32
	srtp               *srtpReceiver
	reports            *srtcpReceiver
	sendAccess         sync.Mutex
	sender             *srtcpSender
	sendBuffer         []byte
	sourceAccess       sync.Mutex
	sources            map[uint32]*receptionStats
	sourceCache        [4]legSourceSlot
	clock              senderClock
	lastHeardAt        time.Time
	heard              atomic.Bool
	heardSenderReport  bool
	lastOversizedCount uint64
	lastOversizedWarn  time.Time
}

func NewStream(config StreamConfig) *Stream {
	config.Remote = config.Remote.Unmap()
	config.Local = config.Local.Unmap()
	logger := config.Logger
	if logger == nil {
		logger = slog.Default()
	}
	now := time.Now()
	return &Stream{
		config:     config,
		logger:     logger,
		epoch:      now.Add(-time.Second),
		done:       make(chan struct{}),
		keyframe:   make(chan struct{}, 1),
		ltrCh:      make(chan struct{}, 1),
		reportWake: make(chan struct{}, 1),
		rateWake:   make(chan struct{}, 1),
		rate:       newRateFeedback(now),
	}
}

func (s *Stream) monoNano(t time.Time) int64 {
	if s.epoch.IsZero() {
		return t.UnixNano()
	}
	return t.Sub(s.epoch).Nanoseconds()
}

func (s *Stream) monoTime(ns int64) time.Time {
	if s.epoch.IsZero() {
		return time.Unix(0, ns)
	}
	return s.epoch.Add(time.Duration(ns))
}

func (s *Stream) transientUDPTimeout() time.Duration {
	if s.transientDeadline > 0 {
		return s.transientDeadline
	}
	return transientUDPDeadline
}

func (s *Stream) HandleRectangle(payload []byte) error {
	reply, err := parseReply(payload)
	if err == nil {
		switch message := reply.(type) {
		case *Ports:
			err = s.handlePorts(message)
		case *Answer:
			s.access.Lock()
			s.answer = message
			s.latestAnswer.Store(message)
			s.stats.Answer = *message
			s.restartExpected = false
			s.restartExpectedAt = time.Time{}
			s.rate.restart()
			s.stats.OneWayDelay = 0
			s.owrd.Store(0)
			s.owrdUpdatedAt.Store(0)
			s.owrdPrev = 0
			s.owrdWindowStart = 0
			s.owrdWindowMax = 0
			s.owrdSampledAt = time.Time{}
			s.restartedAt = time.Time{}
			s.awaitPacketsLocked()
			s.answeredAt = time.Now()
			video := s.video
			s.access.Unlock()
			s.reportReset.Store(true)
			select {
			case s.reportWake <- struct{}{}:
			default:
			}
			video.wakeRead()
		case *ServerError:
			err = message
		}
	}
	if err != nil {
		s.stop(err)
	}
	return err
}

func (s *Stream) handlePorts(ports *Ports) error {
	s.config.Offer.hdr.Store(ports.Video.HDR)
	s.access.Lock()
	s.stats.Ports = *ports
	if s.isDone() {
		s.access.Unlock()
		return os.ErrClosed
	}
	if !ports.Video.Enabled || ports.Video.Port == 0 {
		s.access.Unlock()
		return E.New("media: server did not enable the video leg (enabled ", ports.Video.Enabled, ", port ", ports.Video.Port, ")")
	}
	if s.ports != nil && s.ports.Video.Port == ports.Video.Port && s.ports.Audio.Port == ports.Audio.Port {
		needRelayRebuild := s.relay != nil && s.config.Relay.active() &&
			(s.relay.ControlClosed() || s.restarts > 0)
		if !needRelayRebuild {
			// Idempotent same-port display resize (keeps direct sockets OR active Plan A relay open without teardown).
			s.ports = ports
			s.restartExpected = false
			s.restartExpectedAt = time.Time{}
			s.awaitPacketsLocked()
			s.access.Unlock()
			return nil
		}
		oldRelay := s.relay
		s.relay = nil
		s.relayAtomic.Store(nil)
		video := s.video
		audio := s.audio
		relayCfg := s.config.Relay
		s.ports = ports
		s.restartExpected = false
		s.restartExpectedAt = time.Time{}
		s.awaitPacketsLocked()
		s.access.Unlock()

		if video != nil {
			video.sendAccess.Lock()
			video.relay = nil
			video.sendAccess.Unlock()
		}
		if audio != nil {
			audio.sendAccess.Lock()
			audio.relay = nil
			audio.sendAccess.Unlock()
		}
		_ = oldRelay.Close()

		var videoInbox, audioInbox *relayLegInbox
		if video != nil {
			videoInbox = video.relayInbox
		}
		if audio != nil {
			audioInbox = audio.relayInbox
		}
		transport, relayErr := s.dialRelayTransport(relayCfg, ports, videoInbox, audioInbox)
		if relayErr != nil {
			if s.isDone() {
				return os.ErrClosed
			}
			return E.Cause(relayErr, "media: rebuild plan-a relay")
		}

		s.access.Lock()
		if s.isDone() {
			s.access.Unlock()
			_ = transport.Close()
			return os.ErrClosed
		}
		s.relay = transport
		s.relayAtomic.Store(transport)
		s.startRelayControlWatcherLocked(transport, video)
		s.access.Unlock()

		if video != nil {
			video.sendAccess.Lock()
			video.relay = transport.video
			video.sendAccess.Unlock()
		}
		if audio != nil {
			audio.sendAccess.Lock()
			audio.relay = transport.audio
			audio.sendAccess.Unlock()
		}
		s.reportReset.Store(true)
		select {
		case s.reportWake <- struct{}{}:
		default:
		}
		video.wakeRead()
		s.logger.Info("media: plan-a relay rebuilt",
			"sessionID", transport.sessionID,
			"videoPort", ports.Video.Port,
			"audioPort", ports.Audio.Port,
			"audioEnabled", audio != nil,
		)
		return nil
	}
	if s.ports != nil {
		prevVideoPort := s.ports.Video.Port
		prevAudioPort := s.ports.Audio.Port
		s.access.Unlock()
		return E.New("media: server moved the media ports from video ", prevVideoPort, " and audio ", prevAudioPort,
			" to video ", ports.Video.Port, " and audio ", ports.Audio.Port)
	}
	relayCfg := s.config.Relay
	offer := s.config.Offer
	s.access.Unlock()

	if relayCfg.active() {
		transport, video, audio, relayErr := s.openRelayTransport(relayCfg, ports)
		if relayErr == nil {
			s.access.Lock()
			if s.isDone() {
				s.access.Unlock()
				_ = transport.Close()
				return os.ErrClosed
			}
			if s.ports != nil {
				s.access.Unlock()
				_ = transport.Close()
				return E.New("media: media ports were already initialized")
			}
			s.relay = transport
			s.relayAtomic.Store(transport)
			s.ports = ports
			s.video = video
			s.audio = audio
			s.wg.Add(2)
			go s.receiveVideo(video)
			go s.feedback()
			if audio != nil {
				s.wg.Add(1)
				go s.receiveAudio(audio)
			}
			s.startRelayControlWatcherLocked(transport, video)
			s.access.Unlock()
			s.logger.Info("media: plan-a relay active",
				"sessionID", transport.sessionID,
				"videoPort", ports.Video.Port,
				"audioPort", ports.Audio.Port,
				"audioEnabled", audio != nil,
			)
			return nil
		}
		if s.isDone() {
			return os.ErrClosed
		}
		if relayCfg.RFBProxied {
			return E.Cause(relayErr, "media: plan-a relay control failed on proxied RFB session")
		}
		s.logger.Warn("media: plan-a relay unavailable, falling back to direct UDP", "error", relayErr)
	}

	video, err := s.openLeg(ports.Video.Port, offer.videoSend[:], offer.videoReceive[:], offer.videoSSRC, videoReceiveBuffer, readBatchSize, false)
	if err != nil {
		return err
	}
	var audio *leg
	if ports.Audio.Enabled && ports.Audio.Port != 0 {
		audio, err = s.openLeg(ports.Audio.Port, offer.audioSend[:], offer.audioReceive[:], offer.audioSSRC, audioReceiveBuffer, audioBatchSize, true)
		if err != nil {
			_ = video.conn.Close()
			return err
		}
	}
	s.access.Lock()
	defer s.access.Unlock()
	if s.isDone() {
		_ = video.conn.Close()
		if audio != nil {
			_ = audio.conn.Close()
		}
		return os.ErrClosed
	}
	if s.ports != nil {
		_ = video.conn.Close()
		if audio != nil {
			_ = audio.conn.Close()
		}
		return E.New("media: media ports were already initialized")
	}
	s.ports = ports
	s.video = video
	s.audio = audio
	s.wg.Add(2)
	go s.receiveVideo(video)
	go s.feedback()
	if audio != nil {
		s.wg.Add(1)
		go s.receiveAudio(audio)
	}
	return nil
}

func (s *Stream) openLeg(port uint16, sendKey []byte, receiveKey []byte, localSSRC uint32, buffer int, batch int, audio bool) (*leg, error) {
	conn, err := dialLeg(s.config.Local, netip.AddrPortFrom(s.config.Remote, port), buffer, audio)
	if err != nil {
		return nil, E.Cause(err, "media: open UDP port ", port)
	}
	reader, created := udpbatch.New(conn, maxDatagram, batch)
	if !created {
		reader = newPacketReader(conn, maxDatagram)
	}
	return &leg{
		conn:        conn,
		reader:      reader,
		localSSRC:   localSSRC,
		srtp:        newSRTPReceiver(receiveKey),
		reports:     newSRTCPReceiver(receiveKey),
		sender:      newSRTCPSender(sendKey),
		sources:     make(map[uint32]*receptionStats),
		lastHeardAt: time.Now(),
	}, nil
}

// sing's Windows syscall read waiters keep their readiness flag after a timed-out
// zero-byte peek, so the next wait calls a blocking recv that ignores the read
// deadline and holds the socket open against Close.
type packetReader struct {
	conn             *net.UDPConn
	maxPacketSize    int
	buf              []byte
	packets          [1][]byte
	droppedOversized atomic.Uint64
}

func newPacketReader(conn *net.UDPConn, maxPacketSize int) *packetReader {
	return &packetReader{
		conn:          conn,
		maxPacketSize: maxPacketSize,
		buf:           make([]byte, maxPacketSize+1),
	}
}

func (r *packetReader) Read() ([][]byte, error) {
	n, err := r.conn.Read(r.buf)
	if err != nil {
		return nil, err
	}
	if n > r.maxPacketSize {
		r.droppedOversized.Add(1)
		return nil, nil
	}
	r.packets[0] = r.buf[:n]
	return r.packets[:], nil
}

func (r *packetReader) Release() {}

func (r *packetReader) DroppedOversized() uint64 {
	return r.droppedOversized.Load()
}

func (l *leg) source(ssrc uint32) *receptionStats {
	slot := &l.sourceCache[ssrc&3]
	if slot.source != nil && slot.ssrc == ssrc {
		return slot.source
	}
	source := l.sources[ssrc]
	if source == nil {
		if len(l.sources) >= maxTrackedVideoSSRC {
			clear(l.sources)
			clear(l.sourceCache[:])
		}
		source = &receptionStats{}
		l.sources[ssrc] = source
	}
	slot.ssrc = ssrc
	slot.source = source
	return source
}

func (l *leg) wakeRead() {
	if l == nil {
		return
	}
	if l.relayInbox != nil {
		l.relayInbox.wakeRead()
		return
	}
	if l.conn != nil {
		_ = l.conn.SetReadDeadline(time.Now())
	}
}

func (s *Stream) send(target *leg, packet []byte) {
	s.sendRTCP(target, packet, false)
}

func (s *Stream) sendRTCP(target *leg, packet []byte, isFIR bool) {
	target.sendAccess.Lock()
	target.sendBuffer = target.sender.appendProtected(target.sendBuffer[:0], packet)
	var err error
	usedRelay := target.relay != nil
	if usedRelay {
		err = target.relay.SendUplink(target.relayLeg, target.sendBuffer, true, isFIR)
	} else if target.conn != nil {
		_, err = target.conn.Write(target.sendBuffer)
	}
	target.sendAccess.Unlock()
	if !usedRelay {
		s.refused(target, err)
	}
}

func isTransientUDPError(err error) bool {
	if errors.Is(err, errPortUnreachable) {
		return false
	}
	return errors.Is(err, syscall.ENOBUFS) ||
		errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.ENETDOWN) ||
		errors.Is(err, syscall.EHOSTDOWN) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.EINTR)
}

func (s *Stream) refused(target *leg, err error) bool {
	if !errors.Is(err, errPortUnreachable) {
		return false
	}
	s.access.Lock()
	if target.heard.Load() && !s.restartExpected && !s.displaysAsleep && s.refusedAt.IsZero() {
		s.refusedAt = time.Now()
		s.refusedPending.Store(true)
	}
	s.access.Unlock()
	return true
}

func (s *Stream) awaitPacketsLocked() {
	s.refusedAt = time.Time{}
	s.refusedPending.Store(false)
	s.answeredAt = time.Time{}
	s.lastVideoPacket = time.Time{}
	s.firstKeyframeRequest = time.Time{}
	s.lastKeyframeRequest = time.Time{}
	s.consecutiveFIRs = 0
	s.nextKeyframeAt.Store(0)
	s.nextKeyframeActiveAt.Store(0)
	for _, target := range []*leg{s.video, s.audio} {
		if target != nil {
			target.heard.Store(false)
		}
	}
}

func (s *Stream) ExpectRestart() {
	s.access.Lock()
	defer s.access.Unlock()
	s.restartExpected = true
	s.restartExpectedAt = time.Time{}
	s.refusedAt = time.Time{}
	s.refusedPending.Store(false)
}

// screensharingd sends the DisplaysSleep and DisplaysWake statuses from its display power
// handler, while its SendFrameBuffer thread, which announces the media ports again after a
// display reconfiguration, blocks until the displays wake (screensharingd 756.36.5.2,
// macOS 27.0.1 26A434, UUID 44908B06-F788-3822-ABC4-2285001F6A8D,
// DisplayNotification_HandlePowerChange 0x1000483d4..0x1000485b8,
// SendFrameBuffer 0x100021720..0x1000217e0, 0x100021aa4..0x100021ad4).
func (s *Stream) SetDisplaysAsleep(asleep bool) bool {
	s.access.Lock()
	if s.displaysAsleep == asleep {
		s.access.Unlock()
		return false
	}
	s.displaysAsleep = asleep
	if !asleep {
		s.restartExpected = false
		s.restartExpectedAt = time.Time{}
	}
	s.restartedAt = time.Time{}
	s.awaitPacketsLocked()
	var wakeVideo *leg
	if !asleep && s.answer != nil {
		s.answeredAt = time.Now()
		wakeVideo = s.video
	}
	s.access.Unlock()
	wakeVideo.wakeRead()
	select {
	case s.rateWake <- struct{}{}:
	default:
	}
	return true
}

func (s *Stream) RequestKeyframe() {
	select {
	case s.keyframe <- struct{}{}:
	default:
	}
	s.wakeVideoRead()
}

func (s *Stream) relayControlClosed() bool {
	t := s.relayAtomic.Load()
	return t != nil && t.ControlClosed()
}

func (s *Stream) startRelayControlWatcherLocked(transport *relayTransport, video *leg) {
	ctrlDone := transport.ControlDone()
	if ctrlDone == nil || video == nil {
		return
	}
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		select {
		case <-s.done:
		case <-ctrlDone:
			video.wakeRead()
		}
	}()
}

func (s *Stream) wakeVideoRead() {
	s.access.Lock()
	video := s.video
	s.access.Unlock()
	video.wakeRead()
}

func (s *Stream) checkOversizedDrops(target *leg, legName string, now time.Time) {
	if target.reader == nil {
		return
	}
	dropped := target.reader.DroppedOversized()
	if dropped <= target.lastOversizedCount {
		return
	}
	if !target.lastOversizedWarn.IsZero() && now.Sub(target.lastOversizedWarn) < oversizedDropWarnInterval {
		return
	}
	delta := dropped - target.lastOversizedCount
	target.lastOversizedCount = dropped
	target.lastOversizedWarn = now
	s.logger.Warn("media: dropped oversized UDP datagrams",
		"leg", legName,
		"dropped", delta,
		"total", dropped,
		"maxDatagram", maxDatagram,
	)
}

func (s *Stream) SetRoundTrip(rtt time.Duration) {
	if rtt <= 0 {
		return
	}
	s.rttNanos.Store(int64(rtt))
	s.access.Lock()
	s.rtt = rtt
	s.access.Unlock()
}

func (s *Stream) refreshRoundTrip() {
	if s.config.RoundTrip == nil {
		return
	}
	if rtt, ok := s.config.RoundTrip(); ok && rtt > 0 {
		s.SetRoundTrip(rtt)
	}
}

func (s *Stream) currentOWRD() time.Duration {
	return time.Duration(s.owrd.Load())
}

func (s *Stream) videoOWRD() time.Duration {
	if updated := s.owrdUpdatedAt.Load(); updated != 0 {
		if delta := time.Duration(s.monoNano(time.Now()) - updated); delta < 0 || delta > owrdFreshnessWindow {
			return 0
		}
	}
	return s.currentOWRD()
}

func (s *Stream) audioOWRD() time.Duration {
	if updated := s.owrdUpdatedAt.Load(); updated != 0 {
		if delta := time.Duration(s.monoNano(time.Now()) - updated); delta >= 0 && delta <= owrdFreshnessWindow {
			return s.currentOWRD()
		}
	}
	if rtt := time.Duration(s.rttNanos.Load()); rtt > 0 && rtt < audioLANRTTThreshold {
		return 0
	}
	return -1
}

func effectiveKeyframeInterval(rtt, owrd time.Duration) time.Duration {
	effectiveRTT := max(rtt, 2*owrd)
	if effectiveRTT <= 0 {
		return keyframeInterval
	}
	return min(max(effectiveRTT*3/2, keyframeInterval), maxKeyframeInterval)
}

func consecutiveKeyframeInterval(base time.Duration, consecutive int) time.Duration {
	if consecutive <= 0 {
		return base
	}
	steps := min(consecutive, 3)
	return min(base+base*time.Duration(steps)/4, maxConsecutiveKeyframeInterval)
}

func (s *Stream) observeOWRDTrendLocked(owrd time.Duration, now time.Time) {
	if s.owrdSampledAt.IsZero() || now.Sub(s.owrdSampledAt) >= owrdTrendResetInterval {
		s.owrdPrev = owrd
		s.owrdWindowStart = owrd
		s.owrdWindowMax = owrd
		s.owrdSampledAt = now
		return
	}
	if now.Sub(s.owrdSampledAt) >= owrdTrendSampleInterval {
		s.owrdPrev = s.owrdWindowStart
		s.owrdWindowStart = owrd
		s.owrdWindowMax = owrd
		s.owrdSampledAt = now
		return
	}
	if owrd > s.owrdWindowMax {
		s.owrdWindowMax = owrd
	}
}

func (s *Stream) owrdRisingLocked(owrd time.Duration, now time.Time) bool {
	if s.owrdSampledAt.IsZero() || now.Sub(s.owrdSampledAt) >= owrdTrendResetInterval {
		return false
	}
	return owrd > owrdRisingMinDelay &&
		owrd-s.owrdPrev > owrdRisingMinDelta &&
		owrd+owrdFallingTolerance >= s.owrdWindowMax
}

func (s *Stream) Stats() StreamStats {
	s.access.Lock()
	stats := s.stats
	relaySession := s.relay
	s.access.Unlock()
	stats.VideoPackets = s.videoPackets.Load()
	stats.VideoPacketsExpected = s.videoPacketsExpected.Load()
	stats.VideoBytes = s.videoBytes.Load()
	stats.VideoAccessUnitsReceived = s.videoAccessUnitsReceived.Load()
	stats.VideoAccessUnits = s.videoAccessUnits.Load()
	stats.VideoFrames = s.videoFrames.Load()
	stats.VideoLosses = s.videoLosses.Load()
	stats.VideoLatePackets = s.videoLatePackets.Load()
	stats.VideoPlayoutDelay = time.Duration(s.videoPlayoutDelay.Load())
	stats.AudioBytes += s.audioBytes.Load()
	stats.AuthFailures += s.audioAuthFailures.Load()
	stats.AudioLosses = s.audioLosses.Load()
	stats.AudioLatePackets = s.audioLatePackets.Load()
	if relaySession != nil {
		stats.RelayActive = true
		stats.RelayFECRecovered, stats.RelayRTXRecovered, stats.RelayDupBlocked = relaySession.stats()
	}
	return stats
}

func (s *Stream) Close() error {
	s.stop(nil)
	s.wg.Wait()
	return nil
}

// An avconferenced crash on macOS 27.0.1 (26A434), 2026-10-05 11:12,
// shows stop waiting for a write lock in VTP_Close while VTPRecvProc is
// blocked in __recvmsg (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID
// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B, _VTP_Close 0x1c10daf24,
// _VTPRecvProc 0x1c10d5bc8).
func (s *Stream) Drain(closed time.Time) {
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	for {
		s.access.Lock()
		video := s.video
		var heard time.Time
		if video != nil {
			heard = video.lastHeardAt
		}
		s.access.Unlock()
		if video == nil {
			return
		}
		now := time.Now()
		wait := max(drainMinimum-now.Sub(closed), drainQuiet-now.Sub(heard))
		wait = min(wait, drainLimit-now.Sub(closed))
		if wait <= 0 {
			return
		}
		if timer == nil {
			timer = time.NewTimer(wait)
		} else {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(wait)
		}
		select {
		case <-s.done:
			return
		case <-timer.C:
		}
	}
}

func (s *Stream) stop(cause error) {
	s.stopOnce.Do(func() {
		s.access.Lock()
		close(s.done)
		video, audio, relaySession := s.video, s.audio, s.relay
		s.access.Unlock()
		if relaySession != nil {
			_ = relaySession.Close()
		}
		if video != nil && video.conn != nil {
			_ = video.conn.Close()
		}
		if audio != nil && audio.conn != nil {
			_ = audio.conn.Close()
		}
		go func() {
			s.wg.Wait()
			if s.config.Sink != nil {
				s.config.Sink.StreamStopped(cause)
			}
		}()
	})
}

// Keep an already scheduled wakeup unless an earlier deadline is needed, the
// current deadline has expired, or the remaining window has narrowed enough
// (including active->idle transitions) to extend to the next idle tick.
func updateReadDeadline(conn *net.UDPConn, current *time.Time, now time.Time, target time.Time, hasTarget bool) {
	updateReadDeadlineWithIdle(conn, current, now, target, hasTarget, idleReceiveTick)
}

func updateReadDeadlineWithIdle(conn *net.UDPConn, current *time.Time, now time.Time, target time.Time, hasTarget bool, idleTick time.Duration) {
	if conn == nil {
		return
	}
	want := now.Add(idleTick)
	if hasTarget && target.Before(want) {
		want = target
	}
	if current.IsZero() || !now.Before(*current) || want.Before(*current) ||
		(want.After(*current) && current.Sub(now) <= idleTick*3/5) {
		_ = conn.SetReadDeadline(want)
		*current = want
	}
}

func updateAudioReadDeadline(conn *net.UDPConn, current *time.Time, due time.Time) {
	if due.IsZero() {
		if !current.IsZero() {
			_ = conn.SetReadDeadline(time.Time{})
			*current = time.Time{}
		}
		return
	}
	if current.IsZero() || !due.Equal(*current) {
		_ = conn.SetReadDeadline(due)
		*current = due
	}
}

type videoDeliveryItem struct {
	format    *VideoFormat
	unit      VideoAccessUnit
	assembler *videoAssembler
}

func (s *Stream) deliverVideo(items <-chan videoDeliveryItem, done chan<- struct{}) {
	defer close(done)
	sink := s.config.Sink
	for item := range items {
		if s.isDone() || sink == nil {
			if item.assembler != nil && item.unit.Data != nil {
				item.assembler.recycleUnitBuffer(item.unit.Data)
			}
			continue
		}
		if item.format != nil {
			sink.VideoFormat(*item.format)
		} else {
			sink.VideoAccessUnit(item.unit)
			if item.assembler != nil {
				item.assembler.recycleUnitBuffer(item.unit.Data)
			}
		}
	}
}

func (s *Stream) receiveVideo(video *leg) {
	defer s.wg.Done()
	defer func() {
		if video.reader != nil {
			video.reader.Release()
		}
		if video.relayInbox != nil {
			video.relayInbox.release()
		}
	}()
	deliveryCh := make(chan videoDeliveryItem, videoDeliveryQueueSize)
	deliveryDone := make(chan struct{})
	go s.deliverVideo(deliveryCh, deliveryDone)
	defer func() {
		close(deliveryCh)
		<-deliveryDone
	}()

	transientLimit := s.transientUDPTimeout()
	var assembler *videoAssembler
	var appliedAnswer *Answer
	var unitsAtAnswer uint64
	var videoArrivedReported bool
	var deadline time.Time
	var nextWakeup time.Time
	var hasWakeup bool
	var transientSince time.Time
	var transientTimer *time.Timer
	defer func() {
		if transientTimer != nil {
			transientTimer.Stop()
		}
	}()
	var batch [readBatchSize]receivedRTP
	var relayBatch [readBatchSize]relayPacket
	var pendingFormat *VideoFormat
	flushPendingFormat := func() bool {
		if pendingFormat == nil {
			return true
		}
		select {
		case deliveryCh <- videoDeliveryItem{format: pendingFormat, assembler: assembler}:
			pendingFormat = nil
			return true
		default:
			return false
		}
	}
	onDeliver := func(output videoOutput) {
		if output.format != nil {
			formatCopy := *output.format
			pendingFormat = &formatCopy
			if !flushPendingFormat() && assembler != nil {
				assembler.requestSync()
			}
			return
		}
		if !flushPendingFormat() {
			if assembler != nil {
				assembler.recycleUnitBuffer(output.unit.Data)
				assembler.requestSync()
			}
			return
		}
		if assembler != nil && assembler.awaitingSync {
			assembler.recycleUnitBuffer(output.unit.Data)
			return
		}
		item := videoDeliveryItem{
			unit:      output.unit,
			assembler: assembler,
		}
		select {
		case deliveryCh <- item:
		default:
			if assembler != nil {
				assembler.recycleUnitBuffer(output.unit.Data)
				assembler.requestSync()
			}
		}
	}
	now := time.Now()
	for {
		var datagrams [][]byte
		var relayDatagrams []relayPacket
		var err error
		if video.relayInbox != nil {
			var want time.Time
			if len(s.keyframe) > 0 || s.latestAnswer.Load() != appliedAnswer {
				want = now
			} else {
				idleTick := idleReceiveTick
				if video.heard.Load() && !s.refusedPending.Load() {
					idleTick = calmIdleReceiveTick
				}
				want = now.Add(idleTick)
				if hasWakeup && nextWakeup.Before(want) {
					want = nextWakeup
				}
			}
			relayDatagrams, err = video.relayInbox.readBatch(want, readBatchSize, relayBatch[:0])
		} else {
			if len(s.keyframe) > 0 || s.latestAnswer.Load() != appliedAnswer {
				updateReadDeadline(video.conn, &deadline, now, now, true)
			} else {
				idleTick := idleReceiveTick
				if video.heard.Load() && !s.refusedPending.Load() {
					idleTick = calmIdleReceiveTick
				}
				updateReadDeadlineWithIdle(video.conn, &deadline, now, nextWakeup, hasWakeup, idleTick)
			}
			datagrams, err = video.reader.Read()
		}
		now = time.Now()
		s.checkOversizedDrops(video, "video", now)
		if err != nil {
			if s.isDone() {
				return
			}
			if errors.Is(err, os.ErrDeadlineExceeded) {
				deadline = time.Time{}
				transientSince = time.Time{}
			} else if isTransientUDPError(err) {
				if transientSince.IsZero() {
					transientSince = now
				} else if now.Sub(transientSince) >= transientLimit {
					s.stop(E.Cause(err, "media: video leg stalled on transient UDP errors"))
					return
				}
				if transientTimer == nil {
					transientTimer = time.NewTimer(receiveTick)
				} else {
					if !transientTimer.Stop() {
						select {
						case <-transientTimer.C:
						default:
						}
					}
					transientTimer.Reset(receiveTick)
				}
				select {
				case <-s.done:
					return
				case <-transientTimer.C:
				}
				now = time.Now()
			} else {
				transientSince = time.Time{}
				if !s.refused(video, err) {
					s.stop(E.Cause(err, "media: read video leg"))
					return
				}
			}
		} else {
			transientSince = time.Time{}
		}
		select {
		case <-s.keyframe:
			if assembler != nil {
				assembler.requestSync()
			}
			s.requestKeyframe(video)
		default:
		}
		prevAnswer := appliedAnswer
		if s.applyVideoAnswer(assembler, &appliedAnswer, &unitsAtAnswer) {
			s.requestKeyframe(video)
		}
		if appliedAnswer != prevAnswer {
			videoArrivedReported = false
		}
		wasAwaitingSync := assembler != nil && assembler.awaitingSync
		var gotRTPPackets bool
		if video.relayInbox != nil {
			gotRTPPackets, err = s.receiveVideoRelayBatch(video, &assembler, appliedAnswer, relayDatagrams, batch[:0], now, onDeliver)
			for i := range relayDatagrams {
				recycleRelayPayload(relayDatagrams[i].data)
			}
			clear(relayDatagrams)
		} else {
			gotRTPPackets, err = s.receiveVideoBatch(video, &assembler, appliedAnswer, datagrams, batch[:0], now, onDeliver)
		}
		if err != nil {
			s.stop(err)
			return
		}
		nowMono := s.monoNano(now)
		flushPendingFormat()
		if assembler != nil {
			assembler.tick(nowMono)
			if assembler.err != nil {
				s.stop(assembler.err)
				return
			}
			assembler.flush(nowMono)
			s.queueVideoAcknowledgment(video, assembler)
			if assembler.wantsKeyframe() {
				s.requestKeyframe(video)
			}
		}
		var stopped bool
		if gotRTPPackets && videoArrivedReported && !wasAwaitingSync && assembler != nil && !assembler.awaitingSync && s.latestAnswer.Load() == appliedAnswer && !s.relayControlClosed() {
			s.storeVideoStats(assembler)
		} else {
			var arrived bool
			stopped, arrived = s.finishVideoCycleState(video, assembler, appliedAnswer, unitsAtAnswer, gotRTPPackets, now)
			if arrived {
				videoArrivedReported = true
			}
		}
		if video.reader != nil {
			video.reader.Release()
		}
		if stopped {
			return
		}
		if assembler != nil {
			if nextAt, ok := assembler.nextTick(nowMono); ok {
				nextWakeup = s.monoTime(nextAt)
				hasWakeup = true
			} else {
				nextWakeup = time.Time{}
				hasWakeup = false
			}
		} else {
			nextWakeup = time.Time{}
			hasWakeup = false
		}
		if pendingFormat != nil {
			retryAt := now.Add(receiveTick)
			if !hasWakeup || retryAt.Before(nextWakeup) {
				nextWakeup = retryAt
				hasWakeup = true
			}
		}
	}
}

type receivedRTP struct {
	packet    rtpPacket
	bytes     int
	recovered bool
}

// Stop at an RTCP packet so sender reports and media are processed in wire order.
func (l *leg) unprotectRTPRun(datagrams [][]byte, packets []receivedRTP) (int, []receivedRTP, uint64) {
	var authFailures uint64
	for index, datagram := range datagrams {
		if len(datagram) == 0 {
			continue
		}
		if isRTCP(datagram) {
			return index, packets, authFailures
		}
		packet, err := l.srtp.unprotect(datagram)
		if err == nil {
			packets = append(packets, receivedRTP{packet: packet, bytes: len(datagram)})
		} else if errors.Is(err, errAuthentication) {
			authFailures++
		}
	}
	return len(datagrams), packets, authFailures
}

func (l *leg) unprotectRelayRTPRun(datagrams []relayPacket, packets []receivedRTP) (int, []receivedRTP, uint64) {
	var authFailures uint64
	for index, item := range datagrams {
		if len(item.data) == 0 {
			continue
		}
		if item.isRTCP || isRTCP(item.data) {
			return index, packets, authFailures
		}
		packet, err := l.srtp.unprotect(item.data)
		if err == nil {
			packets = append(packets, receivedRTP{packet: packet, bytes: len(item.data), recovered: item.recovered})
		} else if errors.Is(err, errAuthentication) {
			authFailures++
		}
	}
	return len(datagrams), packets, authFailures
}

func (s *Stream) syncRelayCongestionFloorLocked() {
	if s.relay == nil {
		s.rate.setCongestionSignal(0, 0, false)
		return
	}
	owrdFloor, burstFloor, active := s.relay.physicalCongestionSignal()
	s.rate.setCongestionSignal(owrdFloor, burstFloor, active)
}

func (s *Stream) recordRTPBatch(target *leg, packets []receivedRTP, authFailures uint64, now time.Time, video bool, awaitingSync bool) {
	if len(packets) == 0 && authFailures == 0 {
		return
	}
	if !video {
		s.recordAudioRTPBatch(target, packets, authFailures, now)
		return
	}
	s.access.Lock()
	s.recordVideoRTPBatchLocked(target, packets, authFailures, now, awaitingSync)
	s.access.Unlock()
}

func (s *Stream) recordAudioRTPBatch(audio *leg, packets []receivedRTP, authFailures uint64, now time.Time) {
	if len(packets) == 0 && authFailures == 0 {
		return
	}
	if authFailures > 0 {
		s.audioAuthFailures.Add(authFailures)
	}
	if len(packets) == 0 {
		return
	}
	var totalBytes uint64
	audio.sourceAccess.Lock()
	for _, received := range packets {
		packet := received.packet
		totalBytes += uint64(received.bytes)
		audio.source(packet.ssrc).recordWithRecovery(packet.sequence, packet.timestamp, audioSampleRate, now, received.recovered)
	}
	audio.sourceAccess.Unlock()
	s.audioBytes.Add(totalBytes)
	audio.heard.Store(true)
	if s.refusedPending.Load() {
		s.access.Lock()
		s.refusedAt = time.Time{}
		s.refusedPending.Store(false)
		s.access.Unlock()
	}
}

func (s *Stream) recordVideoRTPBatchLocked(target *leg, packets []receivedRTP, authFailures uint64, now time.Time, awaitingSync bool) {
	if len(packets) == 0 && authFailures == 0 {
		return
	}
	s.stats.AuthFailures += authFailures
	if len(packets) == 0 {
		return
	}
	target.heard.Store(true)
	s.refusedAt = time.Time{}
	s.refusedPending.Store(false)
	target.lastHeardAt = now
	s.lastVideoPacket = now
	if !awaitingSync {
		s.restartedAt = time.Time{}
		s.restarts = 0
	}
	s.videoPackets.Add(uint64(len(packets)))
	var batchBytes, batchExpected uint64
	for _, received := range packets {
		packet := received.packet
		batchBytes += uint64(received.bytes)
		batchExpected += uint64(target.source(packet.ssrc).recordWithRecovery(packet.sequence, packet.timestamp, videoClockRate, now, received.recovered))
		s.rate.recordWithRecovery(packet.ssrc, packet.sequence, packet.timestamp, now, received.recovered)
	}
	s.videoBytes.Add(batchBytes)
	s.videoPacketsExpected.Add(batchExpected)
	s.syncRelayCongestionFloorLocked()
	owrd := max(time.Duration(s.rate.effectiveOWRDSeconds()*float64(time.Second)), 0)
	s.stats.OneWayDelay = owrd
	s.owrd.Store(int64(owrd))
	s.owrdUpdatedAt.Store(s.monoNano(now))
	s.observeOWRDTrendLocked(owrd, now)
	if s.rateIdle && s.rate.videoArrived && !s.displaysAsleep &&
		s.rate.haveSample && now.Sub(s.rate.sampleArrival) <= rateFeedbackStaleWindow {
		s.rateIdle = false
		select {
		case s.rateWake <- struct{}{}:
		default:
		}
	}
}

func (s *Stream) receiveVideoRelayBatch(video *leg, assembler **videoAssembler, answer *Answer, datagrams []relayPacket, scratch []receivedRTP, now time.Time, onDeliver func(videoOutput)) (bool, error) {
	gotRTP := false
	for len(datagrams) > 0 {
		if item := datagrams[0]; item.isRTCP || isRTCP(item.data) {
			if s.handleReports(video, item.data, now) && *assembler != nil && (*assembler).awaitingSync {
				s.requestKeyframe(video)
			}
			datagrams = datagrams[1:]
			continue
		}
		count, packets, authFailures := video.unprotectRelayRTPRun(datagrams, scratch)
		if len(packets) > 0 {
			gotRTP = true
		}
		s.recordRTPBatch(video, packets, authFailures, now, true, *assembler != nil && (*assembler).awaitingSync)
		for _, received := range packets {
			if *assembler == nil {
				var err error
				*assembler, err = s.startVideoAssembler(video, received.packet, answer)
				if err != nil {
					clear(packets)
					return gotRTP, err
				}
				if *assembler == nil {
					continue
				}
				if onDeliver != nil {
					(*assembler).deferFlush = true
					(*assembler).deliverOut = onDeliver
				}
			}
			(*assembler).push(received.packet, s.monoNano(now))
			if (*assembler).err != nil {
				clear(packets)
				return gotRTP, (*assembler).err
			}
			s.queueVideoAcknowledgment(video, *assembler)
		}
		clear(packets)
		datagrams = datagrams[count:]
	}
	return gotRTP, nil
}

func (s *Stream) receiveVideoBatch(video *leg, assembler **videoAssembler, answer *Answer, datagrams [][]byte, scratch []receivedRTP, now time.Time, onDeliver func(videoOutput)) (bool, error) {
	gotRTP := false
	for len(datagrams) > 0 {
		if datagram := datagrams[0]; isRTCP(datagram) {
			if s.handleReports(video, datagram, now) && *assembler != nil && (*assembler).awaitingSync {
				s.requestKeyframe(video)
			}
			datagrams = datagrams[1:]
			continue
		}
		count, packets, authFailures := video.unprotectRTPRun(datagrams, scratch)
		if len(packets) > 0 {
			gotRTP = true
		}
		s.recordRTPBatch(video, packets, authFailures, now, true, *assembler != nil && (*assembler).awaitingSync)
		for _, received := range packets {
			if *assembler == nil {
				var err error
				*assembler, err = s.startVideoAssembler(video, received.packet, answer)
				if err != nil {
					clear(packets)
					return gotRTP, err
				}
				if *assembler == nil {
					continue
				}
				if onDeliver != nil {
					(*assembler).deferFlush = true
					(*assembler).deliverOut = onDeliver
				}
			}
			(*assembler).push(received.packet, s.monoNano(now))
			if (*assembler).err != nil {
				clear(packets)
				return gotRTP, (*assembler).err
			}
			s.queueVideoAcknowledgment(video, *assembler)
		}
		clear(packets)
		datagrams = datagrams[count:]
	}
	return gotRTP, nil
}

func (s *Stream) queueVideoAcknowledgment(video *leg, assembler *videoAssembler) {
	if order, pending := assembler.takeAcknowledgment(); pending {
		s.pendingLTR.Store(uint64(1)<<48 | uint64(video.localSSRC)<<16 | uint64(order))
		select {
		case s.ltrCh <- struct{}{}:
		default:
		}
	}
}

func (s *Stream) storeVideoStats(assembler *videoAssembler) {
	if assembler == nil {
		return
	}
	s.videoAccessUnitsReceived.Store(assembler.received)
	s.videoAccessUnits.Store(assembler.units)
	s.videoFrames.Store(assembler.frames)
	s.videoLosses.Store(assembler.losses)
	s.videoLatePackets.Store(assembler.late)
	s.videoPlayoutDelay.Store(assembler.playoutDelay)
}

func (s *Stream) finishVideoCycle(video *leg, assembler *videoAssembler, appliedAnswer *Answer, unitsAtAnswer uint64, now time.Time) (stopped bool) {
	stopped, _ = s.finishVideoCycleState(video, assembler, appliedAnswer, unitsAtAnswer, false, now)
	return stopped
}

func (s *Stream) finishVideoCycleState(video *leg, assembler *videoAssembler, appliedAnswer *Answer, unitsAtAnswer uint64, gotRTPPackets bool, now time.Time) (stopped bool, videoArrived bool) {
	s.storeVideoStats(assembler)
	wakeRate := false
	s.access.Lock()
	if assembler != nil {
		if s.answer == appliedAnswer && assembler.units > unitsAtAnswer {
			if !s.rate.videoArrived {
				s.rate.videoArrived = true
				if s.rateIdle && s.rate.haveSample && !s.displaysAsleep {
					s.rateIdle = false
					wakeRate = true
				}
			}
			videoArrived = true
		}
		if !assembler.awaitingSync {
			s.firstKeyframeRequest = time.Time{}
			s.consecutiveFIRs = 0
			s.nextKeyframeAt.Store(0)
			s.nextKeyframeActiveAt.Store(0)
			if gotRTPPackets {
				s.restartedAt = time.Time{}
				s.restarts = 0
			}
		}
	}
	refused, restart, exhausted := s.evaluateVideoSilenceLocked(video, assembler, now)
	s.access.Unlock()
	if wakeRate {
		select {
		case s.rateWake <- struct{}{}:
		default:
		}
	}
	if refused || restart && (exhausted || s.config.Restart == nil || !s.config.Restart()) {
		s.stop(ErrStreamSilent)
		return true, videoArrived
	}
	return false, videoArrived
}

func (s *Stream) checkVideoSilence(video *leg, assembler *videoAssembler, now time.Time) (stopped bool) {
	s.access.Lock()
	refused, restart, exhausted := s.evaluateVideoSilenceLocked(video, assembler, now)
	s.access.Unlock()
	if refused || restart && (exhausted || s.config.Restart == nil || !s.config.Restart()) {
		s.stop(ErrStreamSilent)
		return true
	}
	return false
}

func (s *Stream) evaluateVideoSilenceLocked(video *leg, assembler *videoAssembler, now time.Time) (refused, restart, exhausted bool) {
	if s.displaysAsleep {
		return false, false, false
	}
	restartTimedOut := !s.restartedAt.IsZero() && now.Sub(s.restartedAt) > restartReconfigureLimit
	if s.restartExpected && s.restartedAt.IsZero() {
		if s.restartExpectedAt.IsZero() {
			s.restartExpectedAt = now
		}
		if now.Sub(s.restartExpectedAt) > restartReconfigureLimit {
			s.restartExpected = false
			s.restartExpectedAt = time.Time{}
		} else {
			return false, false, false
		}
	}
	refused = !s.refusedAt.IsZero() && now.Sub(s.refusedAt) > restartLimit
	videoHeard := video.heard.Load()
	noVideoRTP := s.videoPackets.Load() == 0 && !s.answeredAt.IsZero() && now.Sub(s.answeredAt) > restartLimit
	unheard := restartTimedOut || noVideoRTP || (!videoHeard && !s.answeredAt.IsZero() && now.Sub(s.answeredAt) > restartLimit)
	// A stationary display can pause RTP. Only time out an established leg
	// when a known RTCP heartbeat disappears or an ongoing FIR goes unanswered.
	quiet := now.Sub(video.lastHeardAt)
	missedHeartbeat := video.heardSenderReport && quiet > senderReportSilenceLimit
	missedRefresh := assembler != nil && assembler.awaitingSync && !s.firstKeyframeRequest.IsZero() &&
		((now.Sub(s.firstKeyframeRequest) > restartLimit && quiet > restartLimit) ||
			now.Sub(s.firstKeyframeRequest) > senderReportSilenceLimit)
	relayClosed := s.relay != nil && s.relay.ControlClosed() && s.restartedAt.IsZero()
	restart = unheard || relayClosed || videoHeard && (missedHeartbeat || missedRefresh)
	if restart && !refused {
		s.restarts++
		s.answeredAt = time.Time{}
		s.restartedAt = now
		s.firstKeyframeRequest = time.Time{}
		video.heard.Store(false)
		video.lastHeardAt = now
	}
	exhausted = s.restarts > restartAttempts
	return refused, restart, exhausted
}

func (s *Stream) applyVideoAnswer(assembler *videoAssembler, applied **Answer, unitsAtAnswer *uint64) (missedVideo bool) {
	if s.latestAnswer.Load() == *applied {
		return false
	}
	s.access.Lock()
	if s.answer == nil || s.answer == *applied {
		s.access.Unlock()
		return false
	}
	answer := s.answer
	missed := assembler == nil && s.videoPackets.Load() > 0
	s.access.Unlock()

	*applied = answer
	*unitsAtAnswer = 0
	if assembler == nil {
		return missed
	}
	if answer.SSRC != 0 {
		assembler.expectAnswer(answer)
	}
	*unitsAtAnswer = assembler.units
	return false
}

func (s *Stream) startVideoAssembler(video *leg, packet rtpPacket, answer *Answer) (*videoAssembler, error) {
	codec := codecForPayloadType(int(packet.payloadType))
	if codec == 0 {
		return nil, nil
	}
	// AVConference negotiateTilesPerFrame:negotiatedSettings: selects the smaller
	// of local tilesPerVideoFrame and remote tilesPerFrame (AVConference
	// 2235.63.5.2, macOS 27.0.1 26A434, UUID
	// 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
	// -[VCMediaNegotiator negotiateTilesPerFrame:negotiatedSettings:] 0x1c12305b4..0x1c123061c;
	// AVConference 2260.14.1, macOS 27.2 26B5101f, UUID
	// EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
	// -[VCMediaNegotiator negotiateTilesPerFrame:negotiatedSettings:] 0x1c08a32ec..0x1c08a3354).
	bands := s.config.Offer.options.TilesPerFrame
	if answer != nil && answer.TilesPerFrame >= 1 && answer.TilesPerFrame <= bands {
		bands = answer.TilesPerFrame
	}
	if bands > 1 {
		if answer == nil {
			return nil, nil
		}
		if answer.SSRC == 0 || answer.Height <= 0 {
			return nil, E.New("media: the answer gives no layout for ", bands, " bands (SSRC ", answer.SSRC, ", height ", answer.Height, ")")
		}
	}
	assembler := newVideoAssembler(codec, bands, s.config.Offer.options.ImmediatePlayout, s.config.Sink, &video.clock, func() {
		s.requestKeyframe(video)
	})
	assembler.epoch = s.epoch
	assembler.owrdDelay = s.videoOWRD
	assembler.nextKeyframe = s.nextKeyframeDeadline
	assembler.onSync = func() {
		s.access.Lock()
		s.firstKeyframeRequest = time.Time{}
		s.consecutiveFIRs = 0
		s.nextKeyframeAt.Store(0)
		s.nextKeyframeActiveAt.Store(0)
		s.access.Unlock()
	}
	if answer != nil && answer.SSRC != 0 {
		assembler.expectAnswer(answer)
	}
	return assembler, nil
}

func (s *Stream) nextKeyframeDeadline(nowMono int64) int64 {
	due := s.nextKeyframeAt.Load()
	if activeAt := s.nextKeyframeActiveAt.Load(); activeAt > due {
		if lastPkt := s.owrdUpdatedAt.Load(); lastPkt > 0 && nowMono-lastPkt < int64(firHoldoffActivePacketWindow) {
			bypassAt := lastPkt + int64(firHoldoffActivePacketWindow)
			if due > bypassAt {
				bypassAt = due
			}
			due = min(activeAt, bypassAt)
		}
	}
	return due
}

func (s *Stream) requestKeyframe(video *leg) bool {
	now := time.Now()
	nowMono := s.monoNano(now)
	if nextAt := s.nextKeyframeAt.Load(); nextAt > 0 && nowMono < nextAt {
		return false
	}
	if activeAt := s.nextKeyframeActiveAt.Load(); activeAt > 0 && nowMono < activeAt {
		if lastPkt := s.owrdUpdatedAt.Load(); lastPkt > 0 && nowMono-lastPkt < int64(firHoldoffActivePacketWindow) {
			return false
		}
	}
	s.refreshRoundTrip()
	return s.requestKeyframeAt(video, now)
}

func (s *Stream) requestKeyframeAt(video *leg, now time.Time) bool {
	s.access.Lock()
	owrd := s.currentOWRD()
	baseInterval := effectiveKeyframeInterval(s.rtt, owrd)
	videoActive := !s.lastVideoPacket.IsZero() && now.Sub(s.lastVideoPacket) < firHoldoffActivePacketWindow
	interval := baseInterval
	if videoActive {
		interval = consecutiveKeyframeInterval(baseInterval, s.consecutiveFIRs)
		if s.consecutiveFIRs >= 1 &&
			s.owrdRisingLocked(owrd, now) &&
			!s.firstKeyframeRequest.IsZero() && now.Sub(s.firstKeyframeRequest) < firHoldoffMaxElapsed {
			interval += min(firHoldoffMaxExtra, owrd)
		}
	}
	if !s.lastKeyframeRequest.IsZero() && now.Sub(s.lastKeyframeRequest) < interval {
		if baseAt := s.monoNano(s.lastKeyframeRequest.Add(baseInterval)); baseAt > 0 {
			s.nextKeyframeAt.Store(baseAt)
		}
		if videoActive {
			if activeAt := s.monoNano(s.lastKeyframeRequest.Add(interval)); activeAt > 0 {
				s.nextKeyframeActiveAt.Store(activeAt)
			}
		} else {
			s.nextKeyframeActiveAt.Store(0)
		}
		s.access.Unlock()
		return false
	}
	if s.firstKeyframeRequest.IsZero() {
		s.firstKeyframeRequest = now
	}
	s.lastKeyframeRequest = now
	s.consecutiveFIRs++
	s.stats.KeyframeRequests++
	if baseAt := s.monoNano(now.Add(baseInterval)); baseAt > 0 {
		s.nextKeyframeAt.Store(baseAt)
	}
	if videoActive {
		nextActive := consecutiveKeyframeInterval(baseInterval, s.consecutiveFIRs)
		if activeAt := s.monoNano(now.Add(nextActive)); activeAt > 0 {
			s.nextKeyframeActiveAt.Store(activeAt)
		}
	} else {
		s.nextKeyframeActiveAt.Store(0)
	}
	var rtcpBuf [256]byte
	packet := appendKeyframeRequest(rtcpBuf[:0], video.localSSRC, video.sources, now)
	s.access.Unlock()
	s.sendRTCP(video, packet, true)
	return true
}

func (s *Stream) handleReports(target *leg, datagram []byte, now time.Time) bool {
	compound, err := target.reports.unprotect(datagram)
	if err != nil {
		return false
	}
	s.access.Lock()
	defer s.access.Unlock()
	target.lastHeardAt = now
	target.heard.Store(true)
	s.refusedAt = time.Time{}
	s.refusedPending.Store(false)
	target.sourceAccess.Lock()
	nowMono := s.monoNano(now)
	senderReports(compound, func(ssrc uint32, ntpMiddle uint32, timestamp uint32) {
		target.heardSenderReport = true
		s.stats.SenderReports++
		source := target.sources[ssrc]
		if source == nil {
			return
		}
		source.lastSenderReport = ntpMiddle
		source.senderReportAt = now
		target.clock.observe(ssrc, timestamp, nowMono)
	})
	target.sourceAccess.Unlock()
	return true
}

func (s *Stream) receiveAudio(audio *leg) {
	defer s.wg.Done()
	defer func() {
		if audio.reader != nil {
			audio.reader.Release()
		}
		if audio.relayInbox != nil {
			audio.relayInbox.release()
		}
	}()
	receiver := &audioReceiver{
		sink:      s.config.Sink,
		owrdDelay: s.audioOWRD,
	}
	transientLimit := s.transientUDPTimeout()
	var deadline time.Time
	var transientSince time.Time
	var transientTimer *time.Timer
	defer func() {
		if transientTimer != nil {
			transientTimer.Stop()
		}
	}()
	var batch [audioBatchSize]receivedRTP
	var relayBatch [audioBatchSize]relayPacket
	var lastLosses uint64
	var lastLate uint64
	for {
		var datagrams [][]byte
		var relayDatagrams []relayPacket
		var err error
		if audio.relayInbox != nil {
			relayDatagrams, err = audio.relayInbox.readBatch(receiver.nextDeadline(), audioBatchSize, relayBatch[:0])
		} else {
			updateAudioReadDeadline(audio.conn, &deadline, receiver.nextDeadline())
			datagrams, err = audio.reader.Read()
		}
		now := time.Now()
		s.checkOversizedDrops(audio, "audio", now)
		if err != nil {
			if s.isDone() {
				return
			}
			if errors.Is(err, os.ErrDeadlineExceeded) {
				if audio.conn != nil {
					_ = audio.conn.SetReadDeadline(time.Time{})
				}
				deadline = time.Time{}
				transientSince = time.Time{}
			} else if isTransientUDPError(err) {
				if transientSince.IsZero() {
					transientSince = now
				} else if now.Sub(transientSince) >= transientLimit {
					s.stop(E.Cause(err, "media: audio leg stalled on transient UDP errors"))
					return
				}
				if transientTimer == nil {
					transientTimer = time.NewTimer(receiveTick)
				} else {
					if !transientTimer.Stop() {
						select {
						case <-transientTimer.C:
						default:
						}
					}
					transientTimer.Reset(receiveTick)
				}
				select {
				case <-s.done:
					return
				case <-transientTimer.C:
				}
			} else if !s.refused(audio, err) {
				s.stop(E.Cause(err, "media: read audio leg"))
				return
			}
		} else {
			transientSince = time.Time{}
		}
		if audio.relayInbox != nil {
			for remaining := relayDatagrams; len(remaining) > 0; {
				if item := remaining[0]; item.isRTCP || isRTCP(item.data) {
					s.handleReports(audio, item.data, now)
					remaining = remaining[1:]
					continue
				}
				count, packets, authFailures := audio.unprotectRelayRTPRun(remaining, batch[:0])
				s.recordAudioRTPBatch(audio, packets, authFailures, now)
				for _, received := range packets {
					receiver.push(received.packet, now)
				}
				clear(packets)
				remaining = remaining[count:]
			}
			for i := range relayDatagrams {
				recycleRelayPayload(relayDatagrams[i].data)
			}
			clear(relayDatagrams)
		} else {
			for remaining := datagrams; len(remaining) > 0; {
				if datagram := remaining[0]; isRTCP(datagram) {
					s.handleReports(audio, datagram, now)
					remaining = remaining[1:]
					continue
				}
				count, packets, authFailures := audio.unprotectRTPRun(remaining, batch[:0])
				s.recordAudioRTPBatch(audio, packets, authFailures, now)
				for _, received := range packets {
					receiver.push(received.packet, now)
				}
				clear(packets)
				remaining = remaining[count:]
			}
			audio.reader.Release()
		}
		receiver.tick(now)
		if receiver.losses != lastLosses {
			s.audioLosses.Store(receiver.losses)
			lastLosses = receiver.losses
		}
		if receiver.late != lastLate {
			s.audioLatePackets.Store(receiver.late)
			lastLate = receiver.late
		}
	}
}

func (s *Stream) isDone() bool {
	select {
	case <-s.done:
		return true
	default:
		return false
	}
}

type reportSchedule struct {
	startedAt  time.Time
	lastReport time.Time
	punchIndex int
}

func newReportSchedule(now time.Time) reportSchedule {
	return reportSchedule{
		startedAt:  now,
		lastReport: now,
	}
}

func (r *reportSchedule) shouldSend(now time.Time, heard bool) bool {
	if heard {
		r.punchIndex = len(startupReportDelays)
	} else if r.punchIndex < len(startupReportDelays) {
		if now.Sub(r.startedAt) < startupReportDelays[r.punchIndex] {
			return false
		}
		for r.punchIndex < len(startupReportDelays) && now.Sub(r.startedAt) >= startupReportDelays[r.punchIndex] {
			r.punchIndex++
		}
		r.lastReport = now
		return true
	}
	if now.Sub(r.lastReport) >= reportInterval {
		r.lastReport = now
		return true
	}
	return false
}

func (r *reportSchedule) nextDelay(now time.Time, heard bool) time.Duration {
	if !heard && r.punchIndex < len(startupReportDelays) {
		if d := startupReportDelays[r.punchIndex] - now.Sub(r.startedAt); d > 0 {
			return d
		}
		return 0
	}
	if d := reportInterval - now.Sub(r.lastReport); d > 0 {
		return d
	}
	return 0
}

func newIdleReportSchedule(now time.Time) reportSchedule {
	return reportSchedule{
		startedAt:  now,
		lastReport: now,
		punchIndex: len(startupReportDelays),
	}
}

func (s *Stream) feedback() {
	defer s.wg.Done()
	s.sendReports()
	now := time.Now()
	lastKeepalive := now
	schedule := newIdleReportSchedule(now)
	if s.reportReset.Swap(false) {
		schedule = newReportSchedule(now)
		select {
		case <-s.reportWake:
		default:
		}
	}
	nextDelay := func(now time.Time) time.Duration {
		s.access.Lock()
		heard := s.video.heard.Load()
		var delay time.Duration
		switch {
		case !s.displaysAsleep && s.rate.haveSample && s.rate.videoArrived &&
			(now.Sub(s.rate.sampleArrival) <= rateFeedbackStaleWindow ||
				(s.rate.congestionActive && s.rate.congestionOWRDFloor > 0)):
			s.rateIdle = false
			delay = rateFeedbackInterval
		case !s.displaysAsleep && heard && s.rate.haveSample && s.rate.videoArrived:
			s.rateIdle = true
			delay = wifiKeepaliveInterval - now.Sub(lastKeepalive)
			if delay <= 0 {
				delay = wifiKeepaliveInterval
			}
		default:
			s.rateIdle = true
			delay = reportInterval
		}
		s.access.Unlock()
		if reportDelay := schedule.nextDelay(now, heard); reportDelay < delay {
			delay = reportDelay
		}
		if delay < time.Millisecond {
			delay = time.Millisecond
		}
		return delay
	}
	timer := time.NewTimer(nextDelay(now))
	defer timer.Stop()

	runTick := func(now time.Time) {
		s.feedbackTicks.Add(1)
		var report bool
		var keepalive bool
		var heard bool
		s.access.Lock()
		heard = s.video.heard.Load()
		if !s.displaysAsleep {
			s.syncRelayCongestionFloorLocked()
			s.feedbackRTCP, report = s.rate.appendReport(s.feedbackRTCP[:0], s.video.localSSRC, now)
			if !report && heard && s.rate.haveSample && s.rate.videoArrived &&
				now.Sub(s.rate.sampleArrival) > rateFeedbackStaleWindow &&
				now.Sub(lastKeepalive) >= wifiKeepaliveInterval {
				s.feedbackRTCP = appendReceiverReport(s.feedbackRTCP[:0], s.video.localSSRC, s.video.sources, now)
				keepalive = true
			}
		}
		s.access.Unlock()
		if report || keepalive {
			s.send(s.video, s.feedbackRTCP)
			lastKeepalive = now
		}
		if schedule.shouldSend(now, heard) {
			s.sendReports()
			lastKeepalive = now
		}
		timer.Reset(nextDelay(now))
	}

	for {
		select {
		case <-s.done:
			return
		case <-s.reportWake:
			if s.isDone() {
				return
			}
			if s.reportReset.Swap(false) {
				s.sendReports()
				now = time.Now()
				lastKeepalive = now
				schedule = newReportSchedule(now)
				timer.Reset(nextDelay(now))
			}
		case <-s.rateWake:
			if s.isDone() {
				return
			}
			runTick(time.Now())
		case <-s.ltrCh:
			if s.isDone() {
				return
			}
			if pending := s.pendingLTR.Swap(0); pending != 0 {
				ssrc := uint32(pending >> 16)
				order := uint16(pending)
				s.feedbackRTCP = appendReferenceAcknowledgment(s.feedbackRTCP[:0], ssrc, order)
				s.send(s.video, s.feedbackRTCP)
			}
		case now := <-timer.C:
			runTick(now)
		}
	}
}

func (s *Stream) sendReports() {
	s.refreshRoundTrip()
	now := time.Now()
	for _, target := range []*leg{s.video, s.audio} {
		if target == nil {
			continue
		}
		if target == s.audio {
			target.sourceAccess.Lock()
			s.feedbackRTCP = appendReceiverReport(s.feedbackRTCP[:0], target.localSSRC, target.sources, now)
			target.sourceAccess.Unlock()
		} else {
			s.access.Lock()
			s.feedbackRTCP = appendReceiverReport(s.feedbackRTCP[:0], target.localSSRC, target.sources, now)
			s.access.Unlock()
		}
		s.send(target, s.feedbackRTCP)
	}
}
