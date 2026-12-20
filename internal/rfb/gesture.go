package rfb

import (
	"encoding/binary"
	"fmt"
	"math"
	"slices"
	"time"

	E "github.com/sagernet/sing/common/exceptions"
)

type GesturePhase uint32

const (
	PhaseNone      GesturePhase = 0
	PhaseBegan     GesturePhase = 1
	PhaseChanged   GesturePhase = 2
	PhaseEnded     GesturePhase = 4
	PhaseCancelled GesturePhase = 8
	PhaseMayBegin  GesturePhase = 0x80
)

func (p GesturePhase) finished() bool {
	return p == PhaseEnded || p == PhaseCancelled
}

const (
	momentumBegin    uint32 = 1
	momentumContinue uint32 = 2
	momentumEnd      uint32 = 3
)

type SystemCommand uint32

const (
	SystemCommandLaunchpad      SystemCommand = 0x1008fd00
	SystemCommandShowDesktop    SystemCommand = 0x1008fd01
	SystemCommandMissionControl SystemCommand = 0x1008fd02
	SystemCommandAppWindows     SystemCommand = 0x1008fd03
)

func (s SystemCommand) String() string {
	switch s {
	case SystemCommandLaunchpad:
		return "launchpad"
	case SystemCommandShowDesktop:
		return "show-desktop"
	case SystemCommandMissionControl:
		return "mission-control"
	case SystemCommandAppWindows:
		return "app-windows"
	default:
		return fmt.Sprintf("system-command(%#x)", uint32(s))
	}
}

const (
	eventGestureStart   = 1
	eventGestureEnd     = 2
	eventGestureMagnify = 3
	eventGestureRotate  = 5
	eventGestureScroll  = 8
	eventScrollWheel    = 11
	// screensharingd declares user activity for every V2 event from a controlling viewer
	// before dispatching its subtype and forwards subtype 10 to ScreensharingAgent, whose
	// gesture handler frees it without posting an event (screensharingd 756.36.5.2,
	// macOS 27.0.1 26A434, UUID 44908B06-F788-3822-ABC4-2285001F6A8D, sub_100036680
	// 0x10003c104..0x10003c174 and 0x10003fce0; ScreensharingAgent 756.36.5.2,
	// UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3, agent_SSAgent_PostGestureEvent_rpc
	// 0x1000146ac..0x1000146b8, jump table 0x100015d40 entry 9 to 0x100015d0c).
	eventKeepAwake = 10
)

const keepAwakeInterval = 30 * time.Second

const maskMagnify uint64 = 4

const (
	gestureMagnify uint8 = 1 << iota
	gestureRotate
)

type gestureState struct {
	systemCommands   []SystemCommand
	active           uint8
	momentum         *scrollMomentum
	scrollRemainderX float64
	scrollRemainderY float64
}

type scrollMomentum struct {
	stop  chan struct{}
	done  chan struct{}
	x, y  int
	ended bool
}

func eventMessage(version, subtype uint16, body []byte) []byte {
	message := make([]byte, 8+len(body))
	message[0] = 0x17
	binary.BigEndian.PutUint16(message[2:], uint16(4+len(body)))
	binary.BigEndian.PutUint16(message[4:], version)
	binary.BigEndian.PutUint16(message[6:], subtype)
	copy(message[8:], body)
	return message
}

func gestureBoundaryMessage(subtype uint16, seriesType uint32, x, y int) []byte {
	var message [16]byte
	message[0] = 0x17
	binary.BigEndian.PutUint16(message[2:], 4+8)
	binary.BigEndian.PutUint16(message[4:], 1)
	binary.BigEndian.PutUint16(message[6:], subtype)
	binary.LittleEndian.PutUint32(message[8:], seriesType)
	binary.BigEndian.PutUint16(message[12:], clampUint16(x))
	binary.BigEndian.PutUint16(message[14:], clampUint16(y))
	return message[:]
}

func amountMessage(subtype uint16, amount float64, x, y int, phase GesturePhase, mask uint64) []byte {
	var message [36]byte
	message[0] = 0x17
	binary.BigEndian.PutUint16(message[2:], 4+28)
	binary.BigEndian.PutUint16(message[4:], 2)
	binary.BigEndian.PutUint16(message[6:], subtype)
	binary.BigEndian.PutUint64(message[8:], math.Float64bits(amount))
	binary.BigEndian.PutUint16(message[16:], clampUint16(x))
	binary.BigEndian.PutUint16(message[18:], clampUint16(y))
	binary.BigEndian.PutUint64(message[20:], uint64(phase))
	binary.BigEndian.PutUint64(message[28:], mask)
	return message[:]
}

const gestureScrollMessageSize = 8 + 28

func writeGestureScrollMessage(message []byte, deltaX, deltaY float64, phase GesturePhase, x, y int) {
	message[0] = 0x17
	binary.BigEndian.PutUint16(message[2:], 4+28)
	binary.BigEndian.PutUint16(message[4:], 1)
	binary.BigEndian.PutUint16(message[6:], eventGestureScroll)
	binary.BigEndian.PutUint32(message[8:], math.Float32bits(float32(deltaX)))
	binary.BigEndian.PutUint32(message[12:], math.Float32bits(float32(deltaY)))
	binary.BigEndian.PutUint32(message[24:], uint32(phase))
	binary.BigEndian.PutUint16(message[32:], clampUint16(x))
	binary.BigEndian.PutUint16(message[34:], clampUint16(y))
}

func gestureScrollMessage(deltaX, deltaY float64, phase GesturePhase, x, y int) []byte {
	var message [gestureScrollMessageSize]byte
	writeGestureScrollMessage(message[:], deltaX, deltaY, phase, x, y)
	return message[:]
}

func assistCursorMessage(visible bool, x, y int, flags uint32) []byte {
	var message [16]byte
	message[0] = 0x16
	binary.BigEndian.PutUint16(message[2:], 12)
	binary.BigEndian.PutUint16(message[4:], 1)
	message[6] = boolByte(visible)
	binary.BigEndian.PutUint16(message[8:], clampUint16(x))
	binary.BigEndian.PutUint16(message[10:], clampUint16(y))
	binary.BigEndian.PutUint32(message[12:], flags)
	return message[:]
}

func (c *Client) gestureTargetLocked(x, y int) (int, int, error) {
	if c.mode == ModeObserve {
		return 0, 0, E.New("rfb: gestures are not sent while observing")
	}
	if !c.info.Accepts(0x17) {
		return 0, 0, E.New("rfb: the server does not take Apple's gesture messages")
	}
	wireX, wireY := c.wirePositionLocked(x, y)
	return wireX, wireY, nil
}

func (c *Client) sendSeriesGesture(kind uint8, subtype uint16, amount float64, x, y int, phase GesturePhase, mask uint64) error {
	c.access.Lock()
	defer c.access.Unlock()
	wireX, wireY, err := c.gestureTargetLocked(x, y)
	if err != nil {
		return err
	}
	var messages []byte
	if phase == PhaseBegan && c.gestures.active == 0 {
		messages = append(messages, gestureBoundaryMessage(eventGestureStart, 0, wireX, wireY)...)
	}
	if phase == PhaseBegan {
		c.gestures.active |= kind
	}
	messages = append(messages, amountMessage(subtype, amount, wireX, wireY, phase, mask)...)
	if phase.finished() && c.gestures.active&kind != 0 {
		c.gestures.active &^= kind
		if c.gestures.active == 0 {
			messages = append(messages, gestureBoundaryMessage(eventGestureEnd, 0, wireX, wireY)...)
		}
	}
	return c.sendInputLocked(messages, false)
}

func (c *Client) SetKeepsAwake(enabled bool) {
	c.access.Lock()
	c.keepsAwake = enabled
	c.access.Unlock()
}

func (c *Client) keepAwake() {
	c.access.Lock()
	send := c.keepsAwake && c.inputReady && c.mode != ModeObserve
	c.access.Unlock()
	if !send || !c.info.Accepts(0x17) || time.Since(time.Unix(0, c.lastInput.Load())) < keepAwakeInterval {
		return
	}
	_ = c.sendInput(eventMessage(1, eventKeepAwake, nil), false)
}

func (c *Client) SendMagnify(x, y int, magnification float64, phase GesturePhase) error {
	return c.sendSeriesGesture(gestureMagnify, eventGestureMagnify, magnification, x, y, phase, maskMagnify)
}

func (c *Client) SendRotate(x, y int, degrees float64, phase GesturePhase) error {
	return c.sendSeriesGesture(gestureRotate, eventGestureRotate, degrees, x, y, phase, 0)
}

func (c *Client) SendScrollPhase(x, y int, deltaX, deltaY float64, phase GesturePhase) error {
	c.access.Lock()
	var stopped *scrollMomentum
	if phase == PhaseMayBegin || phase == PhaseBegan {
		stopped = c.stopScrollMomentumLocked()
	}
	defer func() {
		c.access.Unlock()
		if stopped != nil {
			close(stopped.stop)
		}
	}()
	wireX, wireY, err := c.gestureTargetLocked(x, y)
	if err != nil {
		return err
	}
	if phase == PhaseMayBegin || phase == PhaseBegan {
		c.gestures.scrollRemainderX, c.gestures.scrollRemainderY = 0, 0
	}
	pointsX := math.Round(deltaX + c.gestures.scrollRemainderX)
	pointsY := math.Round(deltaY + c.gestures.scrollRemainderY)
	c.gestures.scrollRemainderX += deltaX - pointsX
	c.gestures.scrollRemainderY += deltaY - pointsY
	var message [scrollWheelMessageSize + gestureScrollMessageSize]byte
	writeScrollWheelMessage(message[:scrollWheelMessageSize], wireX, wireY, pointsX, pointsY, scrollEvent{phase: phase, continuous: true})
	writeGestureScrollMessage(message[scrollWheelMessageSize:], deltaX, deltaY, phase, wireX, wireY)
	return c.sendInputLocked(message[:], false)
}

const (
	momentumFrame        = time.Second / 60
	momentumDecayPerMs   = 0.994
	momentumStopVelocity = 10
)

func scrollWheelFixedDelta(points float64) int32 {
	const pointsPerLine = 10
	return int32(clampFloat(points/pointsPerLine*65536, math.MinInt32, math.MaxInt32))
}

func scrollWheelHasMotion(deltaX, deltaY float64) bool {
	return scrollWheelFixedDelta(deltaX) != 0 || scrollWheelFixedDelta(deltaY) != 0
}

func takeScrollPoints(delta float64, remainder *float64) int32 {
	*remainder += delta
	whole := math.Trunc(*remainder)
	*remainder -= whole
	return int32(clampFloat(whole, math.MinInt32, math.MaxInt32))
}

func (c *Client) StartScrollMomentum(x, y int, velocityX, velocityY float64) error {
	c.access.Lock()
	stopped := c.stopScrollMomentumLocked()
	wireX, wireY, err := c.gestureTargetLocked(x, y)
	speed := math.Hypot(velocityX, velocityY)
	seconds := momentumFrame.Seconds()
	deltaX := velocityX * seconds
	deltaY := velocityY * seconds
	if err != nil || math.IsNaN(speed) || math.IsInf(speed, 0) || speed < momentumStopVelocity || !scrollWheelHasMotion(deltaX, deltaY) {
		c.access.Unlock()
		if stopped != nil {
			close(stopped.stop)
		}
		return err
	}
	var remX, remY float64
	pointX := takeScrollPoints(deltaX, &remX)
	pointY := takeScrollPoints(deltaY, &remY)
	if err := c.sendInputLocked(scrollWheelMessage(wireX, wireY, deltaX, deltaY, scrollEvent{
		momentum:       momentumBegin,
		continuous:     true,
		overridePoints: true,
		pointX:         pointX,
		pointY:         pointY,
	}), false); err != nil {
		c.access.Unlock()
		if stopped != nil {
			close(stopped.stop)
		}
		return err
	}
	decay := math.Pow(momentumDecayPerMs, float64(momentumFrame)/float64(time.Millisecond))
	momentum := &scrollMomentum{
		stop: make(chan struct{}),
		done: make(chan struct{}),
		x:    wireX,
		y:    wireY,
	}
	c.gestures.momentum = momentum
	c.access.Unlock()
	if stopped != nil {
		close(stopped.stop)
	}
	go c.runMomentum(momentum, velocityX*decay, velocityY*decay, remX, remY)
	return nil
}

func (c *Client) stopScrollMomentumLocked() *scrollMomentum {
	momentum := c.gestures.momentum
	c.gestures.momentum = nil
	if momentum != nil && !momentum.ended {
		momentum.ended = true
		_ = c.sendInputLocked(scrollWheelMessage(momentum.x, momentum.y, 0, 0, scrollEvent{momentum: momentumEnd, continuous: true}), false)
	}
	return momentum
}

func (c *Client) StopScrollMomentum() {
	c.access.Lock()
	momentum := c.stopScrollMomentumLocked()
	c.access.Unlock()
	if momentum != nil {
		close(momentum.stop)
	}
}

func (c *Client) abortScrollMomentum() {
	c.access.Lock()
	momentum := c.gestures.momentum
	c.gestures.momentum = nil
	if momentum != nil {
		momentum.ended = true
	}
	c.access.Unlock()
	if momentum != nil {
		close(momentum.stop)
	}
}

func (c *Client) runMomentum(momentum *scrollMomentum, velocityX, velocityY, remX, remY float64) {
	defer close(momentum.done)
	ticker := time.NewTicker(momentumFrame)
	defer ticker.Stop()
	decay := math.Pow(momentumDecayPerMs, float64(momentumFrame)/float64(time.Millisecond))
	seconds := momentumFrame.Seconds()
	for {
		deltaX := velocityX * seconds
		deltaY := velocityY * seconds
		stopped := math.Hypot(velocityX, velocityY) < momentumStopVelocity || !scrollWheelHasMotion(deltaX, deltaY)
		if !stopped {
			select {
			case <-momentum.stop:
				stopped = true
			case <-ticker.C:
			}
		}
		if stopped {
			c.access.Lock()
			if !momentum.ended {
				momentum.ended = true
				_ = c.sendInputLocked(scrollWheelMessage(momentum.x, momentum.y, 0, 0, scrollEvent{momentum: momentumEnd, continuous: true}), false)
			}
			if c.gestures.momentum == momentum {
				c.gestures.momentum = nil
			}
			c.access.Unlock()
			return
		}
		pointX := takeScrollPoints(deltaX, &remX)
		pointY := takeScrollPoints(deltaY, &remY)
		message := scrollWheelMessage(momentum.x, momentum.y, deltaX, deltaY, scrollEvent{
			momentum:       momentumContinue,
			continuous:     true,
			overridePoints: true,
			pointX:         pointX,
			pointY:         pointY,
		})
		c.access.Lock()
		if momentum.ended {
			c.access.Unlock()
			return
		}
		err := c.sendInputLocked(message, false)
		if err != nil {
			momentum.ended = true
			if c.gestures.momentum == momentum {
				c.gestures.momentum = nil
			}
			c.access.Unlock()
			return
		}
		c.access.Unlock()
		velocityX *= decay
		velocityY *= decay
	}
}

func (c *Client) receiveVendorKeysyms() error {
	length, err := c.stream.u16()
	if err != nil {
		return err
	}
	body, err := c.stream.bytes(int(length))
	if err != nil {
		return err
	}
	var commands []SystemCommand
	if len(body) >= 4 {
		count := int(binary.BigEndian.Uint16(body[2:]))
		for i := 0; i < count && 4+i*4+4 <= len(body); i++ {
			keysym := SystemCommand(binary.BigEndian.Uint32(body[4+i*4:]))
			switch keysym {
			case SystemCommandLaunchpad, SystemCommandShowDesktop, SystemCommandMissionControl, SystemCommandAppWindows:
				commands = append(commands, keysym)
			}
		}
	}
	if !c.info.Accepts(0x10) {
		commands = nil
	}
	c.access.Lock()
	changed := !slices.Equal(commands, c.gestures.systemCommands)
	c.gestures.systemCommands = commands
	c.access.Unlock()
	if changed {
		c.handler.SystemCommandsChanged(slices.Clone(commands))
	}
	return nil
}

func (c *Client) SystemCommands() []SystemCommand {
	c.access.Lock()
	defer c.access.Unlock()
	return slices.Clone(c.gestures.systemCommands)
}

func (c *Client) SendSystemCommand(command SystemCommand) error {
	c.access.Lock()
	if c.mode == ModeObserve {
		c.access.Unlock()
		return E.New("rfb: system command ", command, " is not sent while observing")
	}
	supported := slices.Contains(c.gestures.systemCommands, command)
	wrapBlock, wrapKey := c.wrapBlock, c.wrapKey
	c.access.Unlock()
	if !supported {
		return E.New("rfb: the server does not offer system command ", command)
	}
	message, err := encryptedKeyMessageWithBlock(wrapBlock, wrapKey, 0, uint32(command), true, 0, 0)
	if err != nil {
		return err
	}
	return c.sendInput(message, false)
}

const (
	AssistPointerHighlight uint32 = 1
	AssistPointerArrow     uint32 = 2
	assistPressed          uint32 = 1 << 31
)

func (c *Client) SetAssistCursor(x, y int, pointer uint32, pressed bool) error {
	flags := pointer & 7
	if pressed {
		flags |= assistPressed
	}
	c.access.Lock()
	if !c.info.Accepts(0x16) {
		c.access.Unlock()
		return E.New("rfb: the server does not take the assist cursor")
	}
	wireX, wireY := c.wirePositionLocked(x, y)
	c.access.Unlock()
	return c.sendInput(assistCursorMessage(true, wireX, wireY, flags), false)
}

func (c *Client) HideAssistCursor() error {
	if !c.info.Accepts(0x16) {
		return E.New("rfb: the server does not take the assist cursor")
	}
	return c.sendInput(assistCursorMessage(false, 0, 0, 0), false)
}
