package rfb

import (
	"encoding/binary"
	"errors"
	"net"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
	E "github.com/sagernet/sing/common/exceptions"
)

type mediaSession struct {
	options             media.OfferOptions
	hasOptions          bool
	offer               *media.Offer
	stream              *media.Stream
	sink                media.Sink
	starting            bool
	reconfiguring       bool
	renegotiating       bool
	inPlaceRestarts     int
	unanswered          bool
	reoffer             bool
	portsSeen           bool
	portsPayload        []byte
	ports               media.Ports
	pendingPortsPayload []byte
	pendingPorts        *media.Ports
	videoArrived        atomic.Bool
	suppressStopped     atomic.Bool
	stopMu              sync.Mutex
	stopped             bool
}

func (s *mediaSession) notifyStopped(err error) {
	s.stopMu.Lock()
	if s.stopped {
		s.stopMu.Unlock()
		return
	}
	s.stopped = true
	s.sink.StreamStopped(err)
	s.stopMu.Unlock()
}

type mediaSink struct {
	media.Sink
	client  *Client
	session *mediaSession
}

func (s *mediaSink) VideoAccessUnit(unit media.VideoAccessUnit) {
	if !s.session.videoArrived.Swap(true) {
		s.client.access.Lock()
		if s.client.media == s.session {
			s.session.inPlaceRestarts = 0
		}
		s.client.access.Unlock()
		if err := s.client.releaseInput(); err != nil {
			s.client.logger.Debug("release input", "error", err)
		}
	}
	s.Sink.VideoAccessUnit(unit)
}

func (s *mediaSink) StreamStopped(err error) {
	if s.session.suppressStopped.Load() {
		return
	}
	if err == nil {
		s.session.notifyStopped(nil)
		return
	}
	go s.client.endMediaSession(s.session, err)
}

func canRetryMediaStart(session *mediaSession, err error) bool {
	if session.videoArrived.Load() {
		return false
	}
	refusal, ok := errors.AsType[*media.ServerError](err)
	return ok && (refusal.Type != media.ServerErrorBusy || refusal.SubCode != media.ServerErrorBusySubCode)
}

func (c *Client) endMediaSession(session *mediaSession, cause error) {
	defer session.stream.Close()
	c.mediaLifecycle.Lock()
	c.access.Lock()
	current := c.media == session
	hasPorts := len(session.portsPayload) != 0
	c.access.Unlock()
	if !current {
		c.mediaLifecycle.Unlock()
		return
	}
	if !c.closed.Load() && hasPorts && canRetryMediaStart(session, cause) {
		fallback, err := session.offer.LegacyFallback()
		if err != nil {
			cause = E.Errors(cause, err)
		} else if fallback != nil {
			retry, err := c.startMediaSessionLocked(fallback, session.sink, session, media.OfferOptions{}, false, session.inPlaceRestarts)
			if err != nil && retry != nil {
				defer retry.stream.Close()
			}
			if err == nil {
				c.logger.Debug("retry media stream with compatible offer", "error", cause)
				c.mediaLifecycle.Unlock()
				return
			}
			cause = E.Errors(cause, err)
		}
	}
	c.access.Lock()
	c.media = nil
	c.mediaStopping = true
	_ = c.releaseDisplayChangesLocked()
	c.access.Unlock()
	if err := c.SetMediaStream(false); err != nil {
		c.logger.Debug("return to RFB pictures", "error", err)
	}
	c.mediaLifecycle.Unlock()
	c.access.Lock()
	c.mediaStopping = false
	c.access.Unlock()
	session.notifyStopped(cause)
}

func (c *Client) StartMediaStream(options media.OfferOptions, sink media.Sink) error {
	if !c.info.Accepts(media.ClientMessageMediaStream) {
		return E.New("rfb: the server does not offer a media stream")
	}
	if options.DecoderMaxPixelRate == 0 {
		options.DecoderMaxPixelRate = c.options.DecoderMaxPixelRate
	}
	if options.MaximumFrameRate == 0 {
		options.MaximumFrameRate = c.options.MaximumFrameRate
	}
	offer, err := media.NewOffer(options)
	if err != nil {
		return err
	}
	c.mediaLifecycle.Lock()
	session, err := c.startMediaSessionLocked(offer, sink, nil, options, true, 0)
	c.mediaLifecycle.Unlock()
	if err != nil && session != nil {
		_ = session.stream.Close()
	}
	return err
}

func (c *Client) startMediaSessionLocked(offer *media.Offer, sink media.Sink, previous *mediaSession, options media.OfferOptions, hasOptions bool, inPlaceRestarts int) (*mediaSession, error) {
	if c.closed.Load() {
		return nil, net.ErrClosed
	}
	c.access.Lock()
	if c.media != previous || c.mediaStopping {
		c.access.Unlock()
		return nil, E.New("rfb: the media stream is already running")
	}
	var portsPayload []byte
	var ports media.Ports
	if previous != nil {
		portsPayload = append([]byte(nil), previous.portsPayload...)
		ports = previous.ports
	}
	c.access.Unlock()
	remote := c.conn.RemoteAddr().(*net.TCPAddr).AddrPort().Addr()
	local := c.conn.LocalAddr().(*net.TCPAddr).AddrPort().Addr()
	session := &mediaSession{
		options: options, hasOptions: hasOptions, inPlaceRestarts: inPlaceRestarts,
		offer: offer, sink: sink, starting: true,
		portsPayload: portsPayload, ports: ports, portsSeen: previous != nil, unanswered: previous != nil,
	}
	session.stream = media.NewStream(media.StreamConfig{
		Offer: offer, Remote: remote, Local: local,
		Sink:   &mediaSink{Sink: sink, client: c, session: session},
		Logger: c.logger,
		Relay:  offer.RelayConfig(),
		Restart: func() bool {
			c.access.Lock()
			if c.media != session || c.closed.Load() || c.mediaStopping || c.preparing {
				c.access.Unlock()
				return false
			}
			if c.virtualDisplay != nil {
				c.logger.Warn("media stream is silent after the answer, reconfiguring the virtual display")
				ok := c.reconfigureVirtualDisplayForceLocked(true) == nil
				c.access.Unlock()
				return ok
			}
			if !session.hasOptions || !session.portsSeen || session.renegotiating || !c.mediaStream || session.inPlaceRestarts >= 1 {
				c.access.Unlock()
				return false
			}
			session.renegotiating = true
			c.access.Unlock()
			c.logger.Warn("media stream is silent on physical display, renegotiating media stream in place")
			go c.renegotiateMediaSession(session, true)
			return true
		},
		RoundTrip: func() (time.Duration, bool) {
			stats := c.Statistics()
			return stats.RoundTrip, stats.RoundTripKnown
		},
	})
	c.access.Lock()
	c.media = session
	restarted := c.mediaStarted
	c.mediaStarted = true
	request, hdr := c.virtualDisplay, c.hdr
	c.access.Unlock()
	var err error
	if previous != nil {
		err = session.stream.HandleRectangle(portsPayload)
		if err == nil {
			c.sizeOfferForDisplay(offer)
			err = c.send(offer.Message())
		}
	} else {
		err = c.SetMediaStream(true)
	}
	if err == nil && previous == nil && restarted && request != nil {
		var message []byte
		message, err = c.displayConfiguration(*request, hdr)
		if err == nil {
			err = c.send(message)
		}
	}
	if err != nil {
		c.access.Lock()
		c.media = nil
		_ = c.releaseDisplayChangesLocked()
		c.access.Unlock()
		session.suppressStopped.Store(true)
		_ = c.SetMediaStream(false)
		return session, err
	}
	return session, nil
}

func (c *Client) renegotiateMediaSession(session *mediaSession, consumeRestartBudget bool) {
	c.mediaLifecycle.Lock()
	c.access.Lock()
	if c.media != session || c.closed.Load() || c.mediaStopping {
		c.access.Unlock()
		c.mediaLifecycle.Unlock()
		return
	}
	options := session.options
	sink := session.sink
	nextRestarts := session.inPlaceRestarts
	if consumeRestartBudget {
		nextRestarts++
	}
	c.access.Unlock()

	offer, err := media.NewOffer(options)
	if err != nil {
		c.mediaLifecycle.Unlock()
		cause := err
		if consumeRestartBudget {
			cause = media.ErrStreamSilent
		}
		c.endMediaSession(session, cause)
		return
	}

	session.suppressStopped.Store(true)
	c.access.Lock()
	if c.media != session || c.closed.Load() || c.mediaStopping {
		c.access.Unlock()
		c.mediaLifecycle.Unlock()
		return
	}
	c.media = nil
	c.access.Unlock()
	_ = session.stream.Close()

	if err := c.SetMediaStream(false); err != nil {
		c.mediaLifecycle.Unlock()
		if c.closed.Load() {
			session.notifyStopped(nil)
		} else if consumeRestartBudget {
			session.notifyStopped(media.ErrStreamSilent)
		} else {
			session.notifyStopped(err)
		}
		return
	}

	replacement, err := c.startMediaSessionLocked(offer, sink, nil, options, true, nextRestarts)
	c.mediaLifecycle.Unlock()
	if err != nil {
		if replacement != nil {
			_ = replacement.stream.Close()
		}
		if c.closed.Load() {
			session.notifyStopped(nil)
		} else if consumeRestartBudget {
			session.notifyStopped(media.ErrStreamSilent)
		} else {
			session.notifyStopped(err)
		}
	}
}

func (c *Client) StopMediaStream() error {
	c.mediaLifecycle.Lock()
	c.access.Lock()
	session := c.media
	mediaStream := c.mediaStream
	c.media = nil
	_ = c.releaseDisplayChangesLocked()
	c.access.Unlock()
	var err error
	if session != nil || mediaStream {
		err = c.SetMediaStream(false)
	}
	c.mediaLifecycle.Unlock()
	if session != nil {
		session.suppressStopped.Store(true)
		_ = session.stream.Close()
		session.notifyStopped(nil)
	}
	return err
}

func (c *Client) MediaStream() *media.Stream {
	c.access.Lock()
	defer c.access.Unlock()
	if c.media == nil {
		return nil
	}
	return c.media.stream
}

func portsRequireNewStream(next *media.Ports, bound media.Ports) bool {
	if next == nil {
		return true
	}
	return next.Video.Port != bound.Video.Port ||
		next.Audio.Port != bound.Audio.Port ||
		next.Audio.Enabled != bound.Audio.Enabled
}

func (c *Client) reofferMediaSession(session *mediaSession, pendingPayload []byte, pendingPorts *media.Ports, boundPorts media.Ports) error {
	if len(pendingPayload) == 0 || !portsRequireNewStream(pendingPorts, boundPorts) {
		if len(pendingPayload) > 0 {
			if err := session.stream.HandleRectangle(pendingPayload); err != nil {
				c.logger.Warn("media stream failed", "error", err)
				return nil
			}
		}
		c.access.Lock()
		if c.media != session {
			c.access.Unlock()
			return nil
		}
		if len(pendingPayload) > 0 {
			session.portsPayload = append([]byte(nil), pendingPayload...)
			session.ports = *pendingPorts
		}
		session.unanswered = true
		c.access.Unlock()
		c.sizeOfferForDisplay(session.offer)
		c.access.Lock()
		defer c.access.Unlock()
		if c.media != session {
			return nil
		}
		return c.send(session.offer.Message())
	}

	c.mediaLifecycle.Lock()
	c.access.Lock()
	if c.media != session || c.closed.Load() || c.mediaStopping {
		c.access.Unlock()
		c.mediaLifecycle.Unlock()
		return nil
	}
	offer := session.offer
	sink := session.sink
	options := session.options
	hasOptions := session.hasOptions
	inPlaceRestarts := session.inPlaceRestarts
	videoArrived := session.videoArrived.Load()
	session.suppressStopped.Store(true)
	session.portsPayload = append([]byte(nil), pendingPayload...)
	if pendingPorts != nil {
		session.ports = *pendingPorts
	}
	c.access.Unlock()

	_ = session.stream.Close()
	freshOffer, err := offer.CloneFresh()
	var replacement *mediaSession
	if err == nil {
		replacement, err = c.startMediaSessionLocked(freshOffer, sink, session, options, hasOptions, inPlaceRestarts)
	}
	if err == nil && videoArrived {
		replacement.videoArrived.Store(true)
	}
	c.mediaLifecycle.Unlock()
	if err != nil {
		if replacement != nil {
			_ = replacement.stream.Close()
		}
		c.logger.Warn("media stream reoffer failed", "error", err)
		session.notifyStopped(err)
	}
	return nil
}

func (c *Client) receiveMediaStream() error {
	// ScreenSharing dispatches media subtypes 1/2/3 as ports/answer/error
	// (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
	// -[SSSession handleAVCMediaEncoding:] 0x1cc0e47b4..0x1cc0e47cc,
	// 0x1cc0e4fe4..0x1cc0e5024, 0x1cc0e49b8..0x1cc0e49d0, 0x1cc0e4abc..0x1cc0e4ad4).
	length, err := c.stream.u16()
	if err != nil {
		return err
	}
	payload := binary.BigEndian.AppendUint16(make([]byte, 0, 2+int(length)), length)
	payload = payload[:2+int(length)]
	err = c.stream.readFull(payload[2:])
	if err != nil {
		return err
	}
	messageType := uint16(0)
	if len(payload) >= 4 {
		messageType = binary.BigEndian.Uint16(payload[2:])
	}
	var ports *media.Ports
	if messageType == 1 {
		ports, _ = media.ParsePorts(payload)
	}
	c.access.Lock()
	session := c.media
	sendOffer := false
	skipHandle := false
	reoffer := false
	var (
		pendingPayload []byte
		pendingPorts   *media.Ports
		boundPorts     media.Ports
	)
	if session != nil {
		switch messageType {
		case 1:
			alreadyBound := session.portsSeen && len(session.portsPayload) > 0
			session.portsSeen = true
			session.reconfiguring = false
			// ScreenSharing ignores a ports message while mediaStreamMessage1Received is set,
			// and clears the flag on the answer (ScreenSharing 776.27, macOS 27.0.1 26A434,
			// UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50, -[SSSession handleAVCMediaEncoding:]
			// 0x1cc0e48e0..0x1cc0e48e4, 0x1cc0e49d8..0x1cc0e49e8; ScreenSharing 786.3,
			// macOS 27.2 26B5101f, UUID 21DF7A41-0D38-3DF3-B87A-8A6249686735,
			// -[SSSession handleAVCMediaEncoding:] 0x22e527960..0x22e527964,
			// 0x22e527a58..0x22e527a68).
			if session.unanswered {
				session.pendingPortsPayload = append([]byte(nil), payload...)
				if ports != nil {
					copied := *ports
					session.pendingPorts = &copied
				} else {
					session.pendingPorts = nil
				}
				if ports == nil || *ports != session.ports {
					session.reoffer = true
				}
				skipHandle = true
			} else if alreadyBound && ports != nil && portsRequireNewStream(ports, session.ports) {
				pendingPayload = append([]byte(nil), payload...)
				copied := *ports
				pendingPorts = &copied
				boundPorts = session.ports
				reoffer = true
				skipHandle = true
			} else {
				session.unanswered, sendOffer = true, true
			}
		case 2:
			if !session.portsSeen {
				c.access.Unlock()
				return nil
			}
		case 3:
			session.starting, session.unanswered = false, false
			if session.reoffer {
				session.reoffer = false
				pendingPayload = session.pendingPortsPayload
				pendingPorts = session.pendingPorts
				session.pendingPortsPayload = nil
				session.pendingPorts = nil
				boundPorts = session.ports
				reoffer = true
				skipHandle = true
			}
		}
	}
	c.access.Unlock()
	c.logger.Debug("media stream message", "type", messageType, "bytes", len(payload), "offer", sendOffer || reoffer)
	if session == nil {
		return nil
	}
	if reoffer {
		return c.reofferMediaSession(session, pendingPayload, pendingPorts, boundPorts)
	}
	if skipHandle {
		return nil
	}
	err = session.stream.HandleRectangle(payload)
	if err != nil {
		if messageType == 2 {
			c.access.Lock()
			if c.media == session {
				session.starting, session.unanswered = false, false
			}
			c.access.Unlock()
		}
		c.logger.Warn("media stream failed", "error", err)
		return nil
	}
	if messageType == 1 {
		c.access.Lock()
		if c.media == session {
			session.portsPayload = append([]byte(nil), payload...)
			session.ports = *ports
		}
		c.access.Unlock()
	} else if messageType == 2 {
		c.access.Lock()
		if c.media == session {
			session.starting, session.unanswered = false, false
			if session.reoffer {
				session.reoffer = false
				pendingPayload = session.pendingPortsPayload
				pendingPorts = session.pendingPorts
				session.pendingPortsPayload = nil
				session.pendingPorts = nil
				boundPorts = session.ports
				reoffer = true
			} else {
				err = c.releaseDisplayChangesLocked()
			}
		}
		c.access.Unlock()
		if err != nil {
			return err
		}
		if reoffer {
			return c.reofferMediaSession(session, pendingPayload, pendingPorts, boundPorts)
		}
	}
	if sendOffer {
		c.sizeOfferForDisplay(session.offer)
		c.access.Lock()
		defer c.access.Unlock()
		if c.media != session {
			return nil
		}
		return c.send(session.offer.Message())
	}
	return nil
}

func (c *Client) sizeOfferForDisplay(offer *media.Offer) {
	// ScreenSharing derives the dimensions it passes to GetHEVCDecoderMaxSupportedFrameRate
	// from each SSScreenInfo.frame size multiplied by UIResolution (ScreenSharing 776.27,
	// macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
	// -[SSSession stConfigureServerMediaStream] 0x1cc0e9010..0x1cc0e9048,
	// 0x1cc0e91c0..0x1cc0e91f8).
	c.access.Lock()
	layout := c.layout
	c.access.Unlock()
	if layout == nil || len(layout.Displays) == 0 {
		offer.UpdateVideoDimensions(0, 0)
		return
	}
	display := layout.Displays[0]
	if index := slices.IndexFunc(layout.Displays, func(candidate Display) bool {
		return candidate.ID == layout.Current
	}); index >= 0 {
		display = layout.Displays[index]
	}
	offer.UpdateVideoDimensions(int(float64(display.Logical.Width)*display.Density), int(float64(display.Logical.Height)*display.Density))
}
