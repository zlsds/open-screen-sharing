package libsharing

import (
	"errors"
	"slices"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
	E "github.com/sagernet/sing/common/exceptions"
)

var errMediaStartInvalidated = errors.New("media start invalidated")

type pendingHighPerformance struct {
	offer                       media.OfferOptions
	autoSingleBandOnProxyTunnel bool
	singleBandMaximumBitrate    int64
	singleBandCodecs            []media.Codec
	isRollback                  bool
	ready                       <-chan struct{}
}

func cloneOffer(offer *media.OfferOptions) *media.OfferOptions {
	if offer == nil {
		return nil
	}
	cloned := *offer
	cloned.Codecs = slices.Clone(offer.Codecs)
	if len(offer.Relay.PSK) > 0 {
		cloned.Relay.PSK = slices.Clone(offer.Relay.PSK)
	}
	return &cloned
}

func offersDiffer(a, b media.OfferOptions) bool {
	return a.TilesPerFrame != b.TilesPerFrame ||
		a.PixelFormats != b.PixelFormats ||
		a.MaximumBitrate != b.MaximumBitrate ||
		a.Audio != b.Audio ||
		a.VideoMode != b.VideoMode ||
		a.ImmediatePlayout != b.ImmediatePlayout ||
		!slices.Equal(a.Codecs, b.Codecs)
}

func pendingHighPerformanceOptions(options *HighPerformanceOptions) (pendingHighPerformance, error) {
	offer, err := offerOptions(options)
	if err != nil {
		return pendingHighPerformance{}, err
	}
	pending := pendingHighPerformance{
		offer:                       offer,
		autoSingleBandOnProxyTunnel: options.AutoSingleBandOnProxyTunnel,
		singleBandMaximumBitrate:    options.SingleBandMaximumBitrate,
	}
	if options.SingleBandSupportedCodecs != 0 {
		if options.SingleBandSupportedCodecs&^(DecoderCodecHEVC|DecoderCodecH264) != 0 {
			return pendingHighPerformance{}, E.New("High Performance single-band fallback needs a supported hardware decoder")
		}
		if options.SingleBandSupportedCodecs&DecoderCodecHEVC != 0 {
			pending.singleBandCodecs = append(pending.singleBandCodecs, media.CodecHEVC)
		}
		if options.SingleBandSupportedCodecs&DecoderCodecH264 != 0 {
			pending.singleBandCodecs = append(pending.singleBandCodecs, media.CodecH264)
		}
	}
	return pending, nil
}

func resolveOfferForProxyTunnel(pending pendingHighPerformance, viaProxyTunnel bool) media.OfferOptions {
	if !pending.autoSingleBandOnProxyTunnel || !viaProxyTunnel {
		return pending.offer
	}
	offer := pending.offer
	offer.TilesPerFrame = 1
	offer.PixelFormats &= media.PixelFormatsSDR420
	if pending.singleBandMaximumBitrate > 0 {
		offer.MaximumBitrate = pending.singleBandMaximumBitrate
	}
	if len(pending.singleBandCodecs) > 0 {
		offer.Codecs = slices.Clone(pending.singleBandCodecs)
	}
	return offer
}

func shouldApplySetupHDR(hdr bool, resolvedOffer *media.OfferOptions) bool {
	if !hdr || resolvedOffer == nil {
		return true
	}
	return resolvedOffer.PixelFormats&media.PixelFormat444TenBitFullRange != 0
}

func (s *Session) startMediaStreamWithFallback(client *rfb.Client, offer media.OfferOptions, fallback *media.OfferOptions) error {
	return s.startMediaStreamWithGeneration(client, offer, fallback, nil)
}

func (s *Session) startMediaStreamWithGeneration(client *rfb.Client, offer media.OfferOptions, fallback *media.OfferOptions, expectedGen *uint64) error {
	offer.Codecs = slices.Clone(offer.Codecs)
	if len(offer.Relay.PSK) > 0 {
		offer.Relay.PSK = slices.Clone(offer.Relay.PSK)
	}
	if s.relayDisabledForSession.Load() {
		offer.Relay.Enabled = false
	} else if s.options.RelayEnabled && s.options.RelayRFBPort > 0 && offer.Relay.Enabled {
		offer.Relay.RFBProxied = true
	}
	events := &mediaEvents{
		session:       s,
		client:        client,
		offer:         offer,
		fallbackOffer: cloneOffer(fallback),
		occupied:      make(chan struct{}),
		released:      make(chan struct{}),
	}
	events.active.Store(true)
	s.access.Lock()
	if expectedGen != nil && s.mediaGeneration != *expectedGen {
		s.access.Unlock()
		return errMediaStartInvalidated
	}
	if old := s.highPerformance; old != nil {
		old.active.Store(false)
	}
	s.highPerformance = events
	events.query = s.newPeerMessageLocked()
	s.access.Unlock()
	err := sendPeerMessage(client, events.query, map[string]string{"action": peerQuery})
	if err != nil {
		client.Logger().Debug("ask other clients about High Performance", "error", err)
	} else {
		events.queryDeadline = time.Now().Add(peerQueryTimeout)
	}
	err = client.StartMediaStream(offer, events)
	if err != nil {
		events.active.Store(false)
		s.access.Lock()
		if s.highPerformance == events {
			s.highPerformance = nil
		}
		s.access.Unlock()
		return err
	}
	if expectedGen != nil {
		s.access.Lock()
		stale := s.mediaGeneration != *expectedGen
		stillOurs := s.highPerformance == nil || s.highPerformance == events
		if stale && s.highPerformance == events {
			events.active.Store(false)
			s.highPerformance = nil
		}
		s.access.Unlock()
		if stale {
			if stillOurs {
				_ = client.StopMediaStream()
			}
			return errMediaStartInvalidated
		}
	}
	return nil
}

func (s *Session) restartHighPerformance(options *HighPerformanceOptions) error {
	if s.options.Protocol != ProtocolRFB {
		return E.New("High Performance is not supported over RDP")
	}
	pending, err := pendingHighPerformanceOptions(options)
	if err != nil {
		return err
	}
	s.access.Lock()
	if s.remote == nil || s.disconnecting || s.finished {
		s.access.Unlock()
		return E.New("not connected")
	}
	client, err := rfbClient(s.remote)
	if err != nil {
		s.access.Unlock()
		return err
	}
	s.pendingMediaRestart = &pending
	if !s.restartingMedia {
		s.restartingMedia = true
		go s.runMediaRestartsWithStart(
			client.StopMediaStream,
			func(offer media.OfferOptions, fallback *media.OfferOptions, gen uint64) error {
				return s.startMediaStreamWithGeneration(client, offer, fallback, &gen)
			},
			client.ViaProxyTunnel,
		)
	}
	s.access.Unlock()
	return nil
}

func (s *Session) runMediaRestarts(stop func() error, start func(media.OfferOptions, *media.OfferOptions) error, viaProxyTunnel func() bool) {
	s.runMediaRestartsWithStart(stop, func(offer media.OfferOptions, fallback *media.OfferOptions, _ uint64) error {
		return start(offer, fallback)
	}, viaProxyTunnel)
}

func (s *Session) runMediaRestartsWithStart(stop func() error, start func(media.OfferOptions, *media.OfferOptions, uint64) error, viaProxyTunnel func() bool) {
	for {
		s.access.Lock()
		pending := s.pendingMediaRestart
		if pending == nil || s.disconnecting || s.finished {
			s.pendingMediaRestart = nil
			s.restartingMedia = false
			s.access.Unlock()
			return
		}
		generation := s.mediaGeneration
		s.pendingMediaRestart = nil
		fallback := cloneOffer(s.lastRunningOffer)
		s.plannedMediaStop = true
		s.plannedRestartNotified = false
		s.access.Unlock()

		select {
		case <-s.done:
			s.access.Lock()
			s.plannedMediaStop = false
			s.plannedRestartNotified = false
			s.pendingMediaRestart = nil
			s.restartingMedia = false
			s.access.Unlock()
			return
		default:
		}

		_ = stop()

		s.access.Lock()
		s.plannedMediaStop = false
		notified := s.plannedRestartNotified
		s.plannedRestartNotified = false
		if s.disconnecting || s.finished || s.mediaGeneration != generation {
			s.pendingMediaRestart = nil
			s.restartingMedia = false
			s.access.Unlock()
			return
		}
		coalesced := false
		if newer := s.pendingMediaRestart; newer != nil {
			pending = newer
			s.pendingMediaRestart = nil
			coalesced = true
		}
		s.access.Unlock()

		select {
		case <-s.done:
			s.access.Lock()
			s.pendingMediaRestart = nil
			s.restartingMedia = false
			s.access.Unlock()
			return
		default:
		}

		if pending.ready != nil {
			select {
			case <-pending.ready:
			case <-s.done:
				s.access.Lock()
				s.pendingMediaRestart = nil
				s.restartingMedia = false
				s.access.Unlock()
				return
			}
		}

		s.access.Lock()
		if s.disconnecting || s.finished || s.mediaGeneration != generation {
			s.pendingMediaRestart = nil
			s.restartingMedia = false
			s.access.Unlock()
			return
		}
		s.access.Unlock()

		if coalesced || (!pending.isRollback && !notified) {
			s.handler.OnMediaStopped(MediaErrorRestarting, "")
		}

		offer := resolveOfferForProxyTunnel(*pending, viaProxyTunnel())
		var fallbackForOffer *media.OfferOptions
		if !pending.isRollback && fallback != nil && offersDiffer(*fallback, offer) {
			fallbackForOffer = fallback
		}
		err := start(offer, fallbackForOffer, generation)

		s.access.Lock()
		invalidated := s.mediaGeneration != generation
		stillNoNewOwner := s.highPerformance == nil
		if invalidated {
			s.pendingMediaRestart = nil
			s.restartingMedia = false
		}
		s.access.Unlock()
		if invalidated {
			if err == nil && stillNoNewOwner {
				_ = stop()
			}
			return
		}

		if err != nil {
			select {
			case <-s.done:
				s.access.Lock()
				s.pendingMediaRestart = nil
				s.restartingMedia = false
				s.access.Unlock()
				return
			default:
			}
			s.access.Lock()
			if s.mediaGeneration != generation {
				s.pendingMediaRestart = nil
				s.restartingMedia = false
				s.access.Unlock()
				return
			}
			alive := !s.disconnecting && !s.finished
			hasNext := alive && s.pendingMediaRestart != nil
			s.access.Unlock()
			if alive && !hasNext {
				if fallbackForOffer != nil {
					rbErr := start(*fallbackForOffer, nil, generation)
					s.access.Lock()
					rbInvalidated := s.mediaGeneration != generation
					rbNoNewOwner := s.highPerformance == nil
					if rbInvalidated {
						s.pendingMediaRestart = nil
						s.restartingMedia = false
					}
					s.access.Unlock()
					if rbInvalidated {
						if rbErr == nil && rbNoNewOwner {
							_ = stop()
						}
						return
					}
					if rbErr == nil {
						continue
					}
					select {
					case <-s.done:
						s.access.Lock()
						s.pendingMediaRestart = nil
						s.restartingMedia = false
						s.access.Unlock()
						return
					default:
					}
					s.access.Lock()
					if s.mediaGeneration != generation {
						s.pendingMediaRestart = nil
						s.restartingMedia = false
						s.access.Unlock()
						return
					}
					alive = !s.disconnecting && !s.finished
					hasNext = alive && s.pendingMediaRestart != nil
					s.access.Unlock()
					if !alive || hasNext {
						continue
					}
				}
				s.access.Lock()
				emit := !s.disconnecting && !s.finished && s.mediaGeneration == generation
				if !emit {
					s.pendingMediaRestart = nil
					s.restartingMedia = false
				}
				s.access.Unlock()
				if !emit {
					return
				}
				s.handler.OnMediaStopped(classifyMediaError(err))
			}
		}
	}
}

func (e *mediaEvents) handleStreamStopped(err error) {
	s := e.session
	if !e.active.Load() {
		return
	}
	code, message := classifyMediaError(err)
	if code == MediaErrorBusy {
		retry, ended := e.awaitRelease()
		if ended || !e.active.Load() {
			return
		}
		if retry {
			s.access.Lock()
			stillCurrent := s.highPerformance == e && !s.disconnecting && !s.finished
			s.access.Unlock()
			if !stillCurrent {
				return
			}
			err = e.client.StartMediaStream(e.offer, e)
			if err == nil {
				return
			}
			code, message = classifyMediaError(err)
		}
	}
	s.access.Lock()
	if s.highPerformance != e {
		s.access.Unlock()
		return
	}
	planned := err == nil && s.plannedMediaStop
	supersededByRestart := !planned &&
		s.pendingMediaRestart != nil &&
		!s.disconnecting &&
		!s.finished
	sessionOpen := true
	select {
	case <-s.done:
		sessionOpen = false
	default:
	}
	canRollback := !planned &&
		!supersededByRestart &&
		sessionOpen &&
		!e.running &&
		e.fallbackOffer != nil &&
		code != MediaErrorNone &&
		code != MediaErrorBusy &&
		!s.disconnecting &&
		!s.finished
	fallback := e.fallbackOffer
	e.fallbackOffer = nil
	e.active.Store(false)
	e.running, e.query = false, 0
	s.highPerformance = nil
	spawnRestartWorker := false
	var rollbackReady chan struct{}
	if canRollback {
		rollbackReady = make(chan struct{})
		s.pendingMediaRestart = &pendingHighPerformance{
			offer:      *fallback,
			isRollback: true,
			ready:      rollbackReady,
		}
		if !s.restartingMedia {
			s.restartingMedia = true
			spawnRestartWorker = true
		}
	}
	if planned || supersededByRestart {
		s.plannedRestartNotified = true
	}
	s.access.Unlock()

	if planned || supersededByRestart {
		s.handler.OnMediaStopped(MediaErrorRestarting, "")
		return
	}
	if canRollback {
		s.handler.OnMediaStopped(MediaErrorRestarting, "")
		close(rollbackReady)
		if spawnRestartWorker {
			if e.startFallback != nil {
				go s.runMediaRestarts(
					func() error { return nil },
					func(offer media.OfferOptions, _ *media.OfferOptions) error {
						return e.startFallback(offer)
					},
					func() bool { return false },
				)
			} else {
				client := e.client
				go s.runMediaRestartsWithStart(
					client.StopMediaStream,
					func(offer media.OfferOptions, fb *media.OfferOptions, gen uint64) error {
						return s.startMediaStreamWithGeneration(client, offer, fb, &gen)
					},
					client.ViaProxyTunnel,
				)
			}
		}
		return
	}
	s.handler.OnMediaStopped(code, message)
}
