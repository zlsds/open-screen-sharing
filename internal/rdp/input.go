package rdp

import (
	"encoding/binary"
	"log/slog"
	"maps"
	"math"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf16"

	E "github.com/sagernet/sing/common/exceptions"
)

const (
	inputSynchronize uint16 = 0
	inputScancode    uint16 = 4
	inputUnicode     uint16 = 5
	inputMouse       uint16 = 0x8001

	keyExtended  uint16 = 0x0100
	keyExtended1 uint16 = 0x0200
	keyRelease   uint16 = 0x8000

	pointerWheel        uint16 = 0x0200
	pointerHWheel       uint16 = 0x0400
	pointerMove         uint16 = 0x0800
	pointerLeft         uint16 = 0x1000
	pointerRight        uint16 = 0x2000
	pointerMiddle       uint16 = 0x4000
	pointerDown         uint16 = 0x8000
	pointerRotationMask uint16 = 0x01ff
	wheelStepMaximum           = 255
	wheelStepMinimum           = -256
	maximumWheelUnits          = 120 * 64
	wheelUnitsPerPixel         = 6

	inputFlagUnicode     = 0x0010
	inputFlagFastPath2   = 0x0020
	inputFlagMouseHWheel = 0x0100

	inputEventLength    = 12
	inputHeaderLength   = 4
	maximumInputEvents  = 256
	maximumPendingInput = 16384

	fastPathInputScancode   = 0
	fastPathInputMouse      = 1
	fastPathInputSync       = 3
	fastPathInputUnicode    = 4
	fastPathInputCodeShift  = 5
	fastPathInputFlagsMask  = 0x1f
	fastPathInputRelease    = 0x01
	fastPathInputExtended   = 0x02
	fastPathInputExtended1  = 0x04
	fastPathInputCountShift = 2
	fastPathInputCountLimit = 15
	maximumFastPathEvents   = 255

	// Windows 11 26100 replaces Unicode input events that reach an application before it has read the
	// previous one with the newest character; Notepad still lost characters at 10 ms and none at 15 ms.
	typingInterval = 20 * time.Millisecond
	// Windows 11 26100 handed a Unicode key sent right after a mouse button to the application before
	// the button (12 ms ahead in a WinForms test); a 20 ms gap between pointer and keyboard keeps the order.
	switchInterval = 20 * time.Millisecond

	keepAliveInterval = 30 * time.Second

	scancodeEnter        = 0x1c
	scancodeTab          = 0x0f
	scancodeBackspace    = 0x0e
	scancodeControl      = 0x1d
	scancodeLeftShift    = 0x2a
	scancodeRightShift   = 0x36
	scancodeAlt          = 0x38
	scancodeLeftWindows  = 0x5b
	scancodeRightWindows = 0x5c
	scancodeV            = 0x2f
	scancodeNumLock      = 0x45
	scancodeScroll       = 0x46
	scancodeCapsLock     = 0x3a
)

type lockKeys uint16

const (
	scrollLock lockKeys = 1
	numLock    lockKeys = 2
	capsLock   lockKeys = 4
	kanaLock   lockKeys = 8
)

var pointerButtons = [...]struct {
	mask uint8
	flag uint16
}{
	{ButtonLeft, pointerLeft},
	{ButtonMiddle, pointerMiddle},
	{ButtonRight, pointerRight},
}

type inputEvent struct {
	kind  uint16
	flags uint16
	a     uint16
	b     uint16
}

type inputGroup struct {
	inline              [2]inputEvent
	inlineCount         uint8
	events              []inputEvent
	paced               bool
	motion              bool
	gate                <-chan error
	clipboard           *clipboardChannel
	clipboardGeneration uint64
}

func (g *inputGroup) slice() []inputEvent {
	if g.inlineCount > 0 {
		return g.inline[:g.inlineCount]
	}
	return g.events
}

func (g *inputGroup) hasUnicode() bool {
	for _, e := range g.slice() {
		if e.kind == inputUnicode {
			return true
		}
	}
	return false
}

func (g *inputGroup) hasMouseButton() bool {
	for _, e := range g.slice() {
		if e.kind == inputMouse && e.flags&(pointerLeft|pointerRight|pointerMiddle) != 0 {
			return true
		}
	}
	return false
}

type inputQueue struct {
	send      func(events []inputEvent, motion bool) error
	done      <-chan struct{}
	wake      chan struct{}
	logger    *slog.Logger
	keepAlive bool

	access         sync.Mutex
	pending        []inputGroup
	pendingHead    int
	next           time.Time
	last           time.Time
	lastButton     time.Time
	deliverScratch [2]inputEvent
	unicode        bool
	locks          lockKeys
	locksDown      lockKeys
	pressed        map[uint16]bool
	typed          map[uint32]bool
	buttons        uint8
	scrollX        float64
	scrollY        float64
}

func newInputQueue(send func([]inputEvent, bool) error, done <-chan struct{}, logger *slog.Logger, keepAlive bool) *inputQueue {
	return &inputQueue{
		send:      send,
		done:      done,
		wake:      make(chan struct{}, 1),
		logger:    logger,
		keepAlive: keepAlive,
		locks:     numLock,
		pressed:   make(map[uint16]bool),
		typed:     make(map[uint32]bool),
	}
}

func encodeInputEvents(events []inputEvent) []byte {
	payload := make([]byte, inputHeaderLength+inputEventLength*len(events))
	binary.LittleEndian.PutUint16(payload, uint16(len(events)))
	for i, event := range events {
		wire := payload[inputHeaderLength+inputEventLength*i:]
		binary.LittleEndian.PutUint16(wire[4:], event.kind)
		binary.LittleEndian.PutUint16(wire[6:], event.flags)
		binary.LittleEndian.PutUint16(wire[8:], event.a)
		binary.LittleEndian.PutUint16(wire[10:], event.b)
	}
	return payload
}

func encodeFastPathInput(events []inputEvent) []byte {
	const maxHeader = 3
	buf := make([]byte, maxHeader, maxHeader+1+len(events)*7)
	if len(events) > fastPathInputCountLimit {
		buf = append(buf, byte(len(events)))
	}
	for _, event := range events {
		var flags byte
		if event.flags&keyRelease != 0 {
			flags |= fastPathInputRelease
		}
		switch event.kind {
		case inputSynchronize:
			buf = append(buf, fastPathInputSync<<fastPathInputCodeShift|byte(event.a)&fastPathInputFlagsMask)
		case inputScancode:
			if event.flags&keyExtended != 0 {
				flags |= fastPathInputExtended
			}
			if event.flags&keyExtended1 != 0 {
				flags |= fastPathInputExtended1
			}
			buf = append(buf, fastPathInputScancode<<fastPathInputCodeShift|flags, byte(event.a))
		case inputUnicode:
			buf = binary.LittleEndian.AppendUint16(append(buf, fastPathInputUnicode<<fastPathInputCodeShift|flags), event.a)
		case inputMouse:
			buf = append(buf, fastPathInputMouse<<fastPathInputCodeShift)
			buf = binary.LittleEndian.AppendUint16(buf, event.flags)
			buf = binary.LittleEndian.AppendUint16(buf, event.a)
			buf = binary.LittleEndian.AppendUint16(buf, event.b)
		}
	}
	bodyLen := len(buf) - maxHeader
	var header byte
	if len(events) <= fastPathInputCountLimit {
		header = byte(len(events)) << fastPathInputCountShift
	}
	if length := bodyLen + 2; length < fastPathLengthLong {
		buf[1] = header
		buf[2] = byte(length)
		return buf[1:]
	}
	length := bodyLen + 3
	buf[0] = header
	buf[1] = fastPathLengthLong | byte(length>>8)
	buf[2] = byte(length)
	return buf
}

func scancodeEvent(code uint16, down bool) inputEvent {
	flags := code & (keyExtended | keyExtended1)
	if !down {
		flags |= keyRelease
	}
	return inputEvent{kind: inputScancode, flags: flags, a: code & 0xff}
}

func appendUnicodeEvents(events []inputEvent, character rune, down bool) []inputEvent {
	flags := uint16(0)
	if !down {
		flags = keyRelease
	}
	var units [2]uint16
	for _, unit := range utf16.AppendRune(units[:0], character) {
		events = append(events, inputEvent{kind: inputUnicode, flags: flags, a: unit})
	}
	return events
}

func appendWheelEvents(events []inputEvent, flag uint16, units int, x, y uint16) []inputEvent {
	for units = max(-maximumWheelUnits, min(units, maximumWheelUnits)); units != 0; {
		step := max(wheelStepMinimum, min(units, wheelStepMaximum))
		events = append(events, inputEvent{kind: inputMouse, flags: flag | uint16(step)&pointerRotationMask, a: x, b: y})
		units -= step
	}
	return events
}

func (q *inputQueue) delay(group *inputGroup) time.Duration {
	ready := q.next
	if !q.lastButton.IsZero() && group.hasUnicode() {
		if switched := q.lastButton.Add(switchInterval); switched.After(ready) {
			ready = switched
		}
	}
	return time.Until(ready)
}

func (q *inputQueue) deliver(group *inputGroup) error {
	if clipboard := group.clipboard; clipboard != nil {
		clipboard.access.Lock()
		defer clipboard.access.Unlock()
		if group.clipboardGeneration != clipboard.generation {
			q.logger.Warn("drop paste after the clipboard changed")
			return nil
		}
	}
	events := group.events
	if group.inlineCount > 0 {
		n := int(group.inlineCount)
		copy(q.deliverScratch[:n], group.inline[:n])
		events = q.deliverScratch[:n]
	}
	err := q.send(events, group.motion)
	if err != nil {
		return err
	}
	q.last = time.Now()
	if group.hasMouseButton() {
		q.lastButton = q.last
	}
	if group.paced {
		q.next = q.last.Add(typingInterval)
	}
	return nil
}

func (q *inputQueue) pendingLen() int {
	return len(q.pending) - q.pendingHead
}

func (q *inputQueue) popPending() inputGroup {
	head := q.pending[q.pendingHead]
	q.pending[q.pendingHead] = inputGroup{}
	q.pendingHead++
	if q.pendingHead == len(q.pending) {
		q.pendingHead = 0
		q.pending = q.pending[:0]
	}
	return head
}

func (q *inputQueue) enqueueOne(group inputGroup) error {
	if q.pendingLen()+1 > maximumPendingInput {
		return E.New("rdp: 1 input group does not fit behind ", q.pendingLen(), " waiting ones, limit ", maximumPendingInput)
	}
	if q.pendingLen() == 0 && group.gate == nil && q.delay(&group) <= 0 {
		return q.deliver(&group)
	}
	if group.motion && q.pendingLen() > 0 && q.pending[len(q.pending)-1].motion {
		q.pending[len(q.pending)-1] = group
	} else {
		if q.pendingHead > 0 && len(q.pending) == cap(q.pending) {
			remaining := copy(q.pending, q.pending[q.pendingHead:])
			clear(q.pending[remaining:])
			q.pending = q.pending[:remaining]
			q.pendingHead = 0
		}
		q.pending = append(q.pending, group)
	}
	select {
	case q.wake <- struct{}{}:
	default:
	}
	return nil
}

func (q *inputQueue) enqueue(groups ...inputGroup) error {
	if q.pendingLen()+len(groups) > maximumPendingInput {
		return E.New("rdp: ", len(groups), " input groups do not fit behind ", q.pendingLen(), " waiting ones, limit ", maximumPendingInput)
	}
	for q.pendingLen() == 0 && len(groups) > 0 && groups[0].gate == nil && q.delay(&groups[0]) <= 0 {
		err := q.deliver(&groups[0])
		if err != nil {
			return err
		}
		groups = groups[1:]
	}
	if len(groups) == 0 {
		return nil
	}
	for _, group := range groups {
		if group.motion && q.pendingLen() > 0 && q.pending[len(q.pending)-1].motion {
			q.pending[len(q.pending)-1] = group
		} else {
			if q.pendingHead > 0 && len(q.pending) == cap(q.pending) {
				remaining := copy(q.pending, q.pending[q.pendingHead:])
				clear(q.pending[remaining:])
				q.pending = q.pending[:remaining]
				q.pendingHead = 0
			}
			q.pending = append(q.pending, group)
		}
	}
	select {
	case q.wake <- struct{}{}:
	default:
	}
	return nil
}

func (q *inputQueue) run() {
	timer := time.NewTimer(time.Hour)
	timer.Stop()
	defer timer.Stop()
	for {
		q.access.Lock()
		var timerC <-chan time.Time
		var gate <-chan error
		if q.pendingLen() == 0 {
			q.pending = nil
			q.pendingHead = 0
			if q.keepAlive {
				idle := time.Since(q.last)
				if idle >= keepAliveInterval {
					// Windows 11 26200 resets both the idle session limit and GetLastInputInfo on a synchronize
					// event that leaves the lock keys unchanged.
					syncGroup := inputGroup{
						inline:      [2]inputEvent{{kind: inputSynchronize, a: uint16(q.locks)}},
						inlineCount: 1,
					}
					err := q.deliver(&syncGroup)
					q.access.Unlock()
					if err != nil {
						return
					}
					continue
				}
				timer.Reset(keepAliveInterval - idle)
				timerC = timer.C
			}
		} else if head := &q.pending[q.pendingHead]; head.gate != nil {
			gate = head.gate
		} else if wait := q.delay(head); wait > 0 {
			timer.Reset(wait)
			timerC = timer.C
		} else {
			popped := q.popPending()
			err := q.deliver(&popped)
			q.access.Unlock()
			if err != nil {
				return
			}
			continue
		}
		q.access.Unlock()
		select {
		case <-q.wake:
			timer.Stop()
		case <-timerC:
		case err := <-gate:
			timer.Stop()
			q.open(gate, err)
		case <-q.done:
			return
		}
	}
}

func (q *inputQueue) open(gate <-chan error, err error) {
	q.access.Lock()
	defer q.access.Unlock()
	if q.pendingLen() == 0 || q.pending[q.pendingHead].gate != gate {
		return
	}
	if err != nil {
		q.popPending()
		q.logger.Warn("drop input that waited for the server", "error", err)
		return
	}
	q.pending[q.pendingHead].gate = nil
}

func (q *inputQueue) reactivate(unicode bool) []inputEvent {
	q.access.Lock()
	defer q.access.Unlock()
	if n := q.pendingLen(); n > 0 {
		q.logger.Warn("drop input queued before reactivation", "groups", n)
	}
	clear(q.pending[q.pendingHead:])
	q.pending = nil
	q.pendingHead = 0
	q.locksDown = 0
	q.unicode = unicode
	return q.synchronize(q.locks)
}

func (q *inputQueue) synchronize(locks lockKeys) []inputEvent {
	maps.DeleteFunc(q.pressed, func(code uint16, _ bool) bool { return !slices.Contains(modifierScancodes, code) })
	events := []inputEvent{{kind: inputSynchronize, a: uint16(locks)}}
	for _, code := range modifierScancodes {
		if q.pressed[code] {
			events = append(events, scancodeEvent(code, true))
		}
	}
	return events
}

func (q *inputQueue) setLocks(locks lockKeys) {
	q.access.Lock()
	q.locks = locks
	q.access.Unlock()
}

func (q *inputQueue) setLock(lock lockKeys, on bool, active bool) error {
	locks := q.locks &^ lock
	if on {
		locks |= lock
	}
	if active {
		err := q.enqueue(inputGroup{events: q.synchronize(locks)})
		if err != nil {
			return err
		}
	}
	q.locks = locks
	return nil
}

func (q *inputQueue) scancode(code uint16, down bool) error {
	err := q.enqueueOne(inputGroup{
		inline:      [2]inputEvent{scancodeEvent(code, down)},
		inlineCount: 1,
	})
	if err != nil {
		return err
	}
	var lock lockKeys
	switch code {
	case scancodeScroll:
		lock = scrollLock
	case scancodeNumLock:
		lock = numLock
	case scancodeCapsLock:
		lock = capsLock
	}
	if down {
		if q.locksDown&lock == 0 {
			q.locks ^= lock
		}
		q.locksDown |= lock
		q.pressed[code] = true
	} else {
		q.locksDown &^= lock
		delete(q.pressed, code)
	}
	return nil
}

func (q *inputQueue) movePointer(x, y uint16, buttons uint8) error {
	changed := q.buttons ^ buttons
	if changed == 0 {
		return q.enqueueOne(inputGroup{
			inline:      [2]inputEvent{{kind: inputMouse, flags: pointerMove, a: x, b: y}},
			inlineCount: 1,
			motion:      true,
		})
	}
	var buf [len(pointerButtons)]inputEvent
	n := 0
	for _, button := range pointerButtons {
		if changed&button.mask == 0 {
			continue
		}
		flags := button.flag
		if buttons&button.mask != 0 {
			flags |= pointerDown
		}
		buf[n] = inputEvent{kind: inputMouse, flags: flags, a: x, b: y}
		n++
	}
	var group inputGroup
	if n <= len(group.inline) {
		copy(group.inline[:n], buf[:n])
		group.inlineCount = uint8(n)
	} else {
		group.events = append([]inputEvent(nil), buf[:n]...)
	}
	err := q.enqueueOne(group)
	if err != nil {
		return err
	}
	q.buttons = buttons
	return nil
}

func (q *inputQueue) scroll(x, y uint16, unitsX, unitsY float64, horizontal bool) error {
	q.scrollX += unitsX
	q.scrollY += unitsY
	wholeX, wholeY := int(q.scrollX), int(q.scrollY)
	q.scrollX -= float64(wholeX)
	q.scrollY -= float64(wholeY)
	if !horizontal {
		wholeX = 0
	}
	if wholeX == 0 && wholeY == 0 {
		return nil
	}
	events := []inputEvent{{kind: inputMouse, flags: pointerMove, a: x, b: y}}
	events = appendWheelEvents(events, pointerWheel, wholeY, x, y)
	events = appendWheelEvents(events, pointerHWheel, wholeX, x, y)
	return q.enqueue(inputGroup{events: events})
}

func (c *Client) position(x, y int) (uint16, uint16) {
	width, height := int(c.graphics.width.Load()), int(c.graphics.height.Load())
	return uint16(max(0, min(x, width-1))), uint16(max(0, min(y, height-1)))
}

func (c *Client) SendPointer(x, y int, buttons uint8) error {
	if !c.session.active.Load() {
		return nil
	}
	wireX, wireY := c.position(x, y)
	c.input.access.Lock()
	defer c.input.access.Unlock()
	return c.input.movePointer(wireX, wireY, buttons&(ButtonLeft|ButtonMiddle|ButtonRight))
}

func (c *Client) SendScroll(x, y int, deltaX, deltaY float64) error {
	if math.IsNaN(deltaX) || math.IsNaN(deltaY) || math.IsInf(deltaX, 0) || math.IsInf(deltaY, 0) {
		return E.New("rdp: scroll delta (", deltaX, ", ", deltaY, ") is not finite")
	}
	if !c.session.active.Load() {
		return nil
	}
	wireX, wireY := c.position(x, y)
	unitsPerPixel := wheelUnitsPerPixel * 100 / float64(c.display.layoutScale())
	horizontal := c.session.inputFlags.Load()&inputFlagMouseHWheel != 0
	c.input.access.Lock()
	defer c.input.access.Unlock()
	return c.input.scroll(wireX, wireY, -deltaX*unitsPerPixel, deltaY*unitsPerPixel, horizontal)
}

func (c *Client) SendText(text string) error {
	if !c.session.active.Load() {
		return nil
	}
	c.input.access.Lock()
	defer c.input.access.Unlock()
	var groups []inputGroup
	var skipped int
	for _, character := range strings.ReplaceAll(text, "\r\n", "\n") {
		var code uint16
		switch character {
		case '\n', '\r':
			code = scancodeEnter
		case '\t':
			code = scancodeTab
		case '\b':
			code = scancodeBackspace
		}
		if code != 0 {
			groups = append(groups, inputGroup{
				inline:      [2]inputEvent{scancodeEvent(code, true), scancodeEvent(code, false)},
				inlineCount: 2,
				paced:       true,
			})
			continue
		}
		if c.input.unicode {
			var units [2]uint16
			encoded := utf16.AppendRune(units[:0], character)
			if len(encoded) == 1 {
				groups = append(groups, inputGroup{
					inline: [2]inputEvent{
						{kind: inputUnicode, a: encoded[0]},
						{kind: inputUnicode, flags: keyRelease, a: encoded[0]},
					},
					inlineCount: 2,
					paced:       true,
				})
			} else {
				events := make([]inputEvent, 0, len(encoded)*2)
				for _, u := range encoded {
					events = append(events, inputEvent{kind: inputUnicode, a: u})
				}
				for _, u := range encoded {
					events = append(events, inputEvent{kind: inputUnicode, flags: keyRelease, a: u})
				}
				groups = append(groups, inputGroup{events: events, paced: true})
			}
			continue
		}
		events := c.input.keystroke(character)
		if events == nil {
			skipped++
			continue
		}
		groups = append(groups, inputGroup{events: events, paced: true})
	}
	err := c.input.enqueue(groups...)
	if err != nil {
		return err
	}
	if skipped > 0 {
		return E.New("rdp: the server does not accept Unicode input, and ", skipped, " characters have no key")
	}
	return nil
}

func (c *Client) Paste(text string) error {
	if !c.session.active.Load() {
		return nil
	}
	accepted := make(chan error, 1)
	generation, err := c.clipboard.setText(text, accepted)
	if err != nil {
		return err
	}
	c.input.access.Lock()
	defer c.input.access.Unlock()
	events := []inputEvent{scancodeEvent(scancodeV, true), scancodeEvent(scancodeV, false)}
	if !c.input.pressed[scancodeControl] && !c.input.pressed[keyExtended|scancodeControl] {
		events = []inputEvent{scancodeEvent(scancodeControl, true), events[0], events[1], scancodeEvent(scancodeControl, false)}
	}
	return c.input.enqueue(inputGroup{events: events, gate: accepted, clipboard: c.clipboard, clipboardGeneration: generation})
}
