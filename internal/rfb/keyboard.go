package rfb

import (
	"crypto/cipher"
	"encoding/binary"
	"errors"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

type KeyboardType uint16

const (
	KeyboardANSI KeyboardType = 40
	KeyboardISO  KeyboardType = 41
	KeyboardJIS  KeyboardType = 42
)

const (
	keyFlagKeyCodeValid  uint8 = 1
	keyFlagPreferKeyCode uint8 = 2
)

const keysymVoid uint32 = 0xffffff

const macKeyCodeCommand uint16 = 55

const (
	pasteRestoreMinimum       = 150 * time.Millisecond
	pasteFetchTimeout         = 150 * time.Millisecond
	pasteEchoWindow           = 3 * time.Second
	maxRestorePasteboardBytes = 256 << 10
	typeTransient             = "org.nspasteboard.TransientType"
)

var pasteRestoreDelay = time.Second

type keyboardState struct {
	queueAccess sync.Mutex
	queue       []func()
	draining    bool

	paste               *textPaste
	pasteboard          *Clipboard
	pasteboardWaiters   []chan *Clipboard
	echoMu              sync.Mutex
	ownPasteboardEchoes []time.Time
	nextPasteboardSeq   uint64
	lastPasteboardSeq   uint64
}

type textPaste struct {
	saved      *Clipboard
	restore    *time.Timer
	due        time.Time
	lastPasted time.Time
}

// screensharingd rejects decrypted events unless bytes 0 and 10 are each 0 or 0xff
// (screensharingd 756.36.5.2, macOS 27.0.1 26A434, UUID 44908B06-F788-3822-ABC4-2285001F6A8D,
// sub_100036680 0x10003c218..0x10003c234).
func encryptedKeyMessage(key [16]byte, flags uint8, keysym uint32, down bool, keyboardType KeyboardType, keyCode uint16) ([]byte, error) {
	return encryptedKeyMessageWithBlock(nil, key, flags, keysym, down, keyboardType, keyCode)
}

func encryptedKeyMessageWithBlock(cipherBlock cipher.Block, key [16]byte, flags uint8, keysym uint32, down bool, keyboardType KeyboardType, keyCode uint16) ([]byte, error) {
	message := make([]byte, 18)
	message[0] = 0x10
	message[1] = flags
	block := message[2:]
	block[0] = 0xff
	block[1] = boolByte(down)
	binary.BigEndian.PutUint32(block[2:], keysym)
	binary.BigEndian.PutUint16(block[12:], uint16(keyboardType))
	binary.BigEndian.PutUint16(block[14:], keyCode)
	if cipherBlock != nil {
		cipherBlock.Encrypt(block, block)
		return message, nil
	}
	err := encryptECB(key[:], block)
	if err != nil {
		return nil, err
	}
	return message, nil
}

func (c *Client) SupportsKeyCodes() bool {
	return c.info.Accepts(0x10)
}

func (c *Client) observing() bool {
	c.access.Lock()
	defer c.access.Unlock()
	return c.mode == ModeObserve
}

func (c *Client) SendKeyCode(keyCode uint16, keyboardType KeyboardType, keysym uint32, down bool) error {
	if !c.SupportsKeyCodes() {
		if keysym == 0 {
			return nil
		}
		return c.SendKey(keysym, down)
	}
	c.access.Lock()
	if c.mode == ModeObserve {
		c.access.Unlock()
		return E.New("rfb: key events are not sent while observing")
	}
	c.trackKeyLocked(keysym, down)
	message, err := encryptedKeyMessageWithBlock(c.wrapBlock, c.wrapKey, keyFlagKeyCodeValid|keyFlagPreferKeyCode, appleKeysym(keysym), down, keyboardType, keyCode)
	if err != nil {
		c.access.Unlock()
		return err
	}
	err = c.sendKeyboardLocked(message)
	c.access.Unlock()
	return err
}

func (c *Client) sendKeyboardLocked(message []byte) error {
	c.keyboard.queueAccess.Lock()
	if c.keyboard.draining {
		c.keyboard.queue = append(c.keyboard.queue, func() {
			c.sendInput(message, false)
		})
		c.keyboard.queueAccess.Unlock()
		return nil
	}
	c.keyboard.queueAccess.Unlock()
	return c.sendInputLocked(message, false)
}

func (c *Client) sendKeyboard(message []byte) error {
	c.keyboard.queueAccess.Lock()
	if c.keyboard.draining {
		c.keyboard.queue = append(c.keyboard.queue, func() {
			c.sendInput(message, false)
		})
		c.keyboard.queueAccess.Unlock()
		return nil
	}
	c.keyboard.queueAccess.Unlock()
	return c.sendInput(message, false)
}

func (c *Client) enqueueKeyboard(operation func()) {
	c.keyboard.queueAccess.Lock()
	c.keyboard.queue = append(c.keyboard.queue, operation)
	draining := c.keyboard.draining
	c.keyboard.draining = true
	c.keyboard.queueAccess.Unlock()
	if !draining {
		go c.drainKeyboard()
	}
}

func (c *Client) drainKeyboard() {
	for {
		c.keyboard.queueAccess.Lock()
		if len(c.keyboard.queue) == 0 {
			c.keyboard.draining = false
			c.keyboard.queueAccess.Unlock()
			return
		}
		operation := c.keyboard.queue[0]
		c.keyboard.queue = c.keyboard.queue[1:]
		c.keyboard.queueAccess.Unlock()
		operation()
	}
}

func keyboardSourceMessage(id string) []byte {
	message := []byte{0x1a, 0}
	message = binary.BigEndian.AppendUint16(message, uint16(4+len(id)))
	message = binary.BigEndian.AppendUint16(message, 1)
	message = binary.BigEndian.AppendUint16(message, uint16(len(id)))
	return append(message, id...)
}

func (c *Client) SelectKeyboardSource(id string) error {
	if id == "" {
		return E.New("rfb: no input source")
	}
	if c.observing() {
		return E.New("rfb: input source ", strconv.Quote(id), " is not selected while observing")
	}
	message := keyboardSourceMessage(id)
	message = append(message, keyEventMessage(false, keysymVoid)...)
	message = append(message, keyboardSourceMessage("")...)
	return c.sendKeyboard(message)
}

func (c *Client) Paste(clipboard *Clipboard, super bool) error {
	if c.observing() {
		return E.New("rfb: clipboard is not pasted while observing")
	}
	err := c.SetClipboardSync(clipboard)
	if err != nil {
		if errors.Is(err, ErrClipboardSuperseded) {
			return nil
		}
		return err
	}
	apple := c.info.Dialect == DialectApple
	modifier, alternate := KeysymControlLeft, KeysymControlRight
	if apple || super {
		modifier, alternate = KeysymSuperLeft, KeysymSuperRight
	}
	c.access.Lock()
	held := c.heldKeys[modifier] || c.heldKeys[alternate]
	c.access.Unlock()
	press := func(down bool) error {
		if apple {
			return c.SendKeyCode(macKeyCodeCommand, KeyboardANSI, modifier, down)
		}
		return c.SendKey(modifier, down)
	}
	if !held {
		err = press(true)
		if err != nil {
			return err
		}
	}
	err = c.SendKey('v', true)
	if err == nil {
		err = c.SendKey('v', false)
	}
	if !held {
		err = E.Errors(err, press(false))
	}
	return err
}

func (c *Client) PasteText(text string) error {
	if c.info.Dialect != DialectApple {
		return E.New("rfb: only a Mac takes pasted text")
	}
	if c.observing() {
		return E.New("rfb: text is not pasted while observing")
	}
	clipboard := NewTextClipboard(text)
	if len(clipboard.Items) > 0 {
		item := &clipboard.Items[0]
		item.Flavors = append(item.Flavors, ClipboardFlavor{Type: typeTransient, Data: []byte{1}})
	}
	message, err := pasteboardMessage(clipboard, 0)
	if err != nil {
		return err
	}
	command := appleKeysym(KeysymSuperLeft)
	message = append(message, keyEventMessage(true, command)...)
	message = append(message, keyEventMessage(true, 'v')...)
	message = append(message, keyEventMessage(false, 'v')...)
	message = append(message, keyEventMessage(false, command)...)
	c.enqueueKeyboard(func() {
		err := c.pasteText(message)
		if err != nil {
			c.logger.Warn("paste text", "error", err)
		}
	})
	return nil
}

func (c *Client) pasteText(message []byte) error {
	c.access.Lock()
	run := c.keyboard.paste
	reused := run != nil
	if reused {
		run.restore.Stop()
	}
	c.access.Unlock()
	var unsaved error
	if !reused {
		var saved *Clipboard
		saved, unsaved = c.pasteboardToRestore()
		run = &textPaste{saved: saved}
	}
	err := c.sendInput(message, false)
	if err != nil {
		return err
	}
	now := time.Now()
	c.access.Lock()
	c.clipboardGen.Add(1)
	c.localClipboardGen.Add(1)
	if reused && c.keyboard.paste != run {
		if c.keyboard.pasteboard != nil {
			run.saved = restorableClipboard(c.keyboard.pasteboard)
		} else {
			run.saved = nil
		}
	}
	c.keyboard.paste = run
	run.lastPasted = now
	run.due = now.Add(pasteRestoreDelay)
	run.restore = time.AfterFunc(pasteRestoreDelay, func() {
		c.enqueueKeyboard(func() {
			c.restorePasteboard(run)
		})
	})
	c.access.Unlock()
	if unsaved != nil {
		c.logger.Warn("pasteboard is not put back after pasting", "error", unsaved)
		c.handler.ClipboardFailed(ClipboardNotRestored, E.Cause(unsaved, "fetch the pasteboard to restore after pasting"))
	}
	return nil
}

func (c *Client) restorePasteboard(run *textPaste) {
	c.access.Lock()
	if c.keyboard.paste != run || time.Now().Before(run.due) {
		c.access.Unlock()
		return
	}
	c.keyboard.paste = nil
	saved := run.saved
	gen := c.clipboardGen.Load()
	c.access.Unlock()
	if saved == nil || pasteboardArchiveSize(saved) > maxRestorePasteboardBytes {
		return
	}
	c.enqueueBulkClipboard(clipboardSendTask{
		restore:    saved,
		restoreGen: gen,
		apple:      true,
	})
}

func (c *Client) finishPaste() {
	c.access.Lock()
	run := c.keyboard.paste
	c.keyboard.paste = nil
	var saved *Clipboard
	var wait time.Duration
	if run != nil {
		run.restore.Stop()
		saved = run.saved
		wait = time.Until(run.lastPasted.Add(pasteRestoreMinimum))
	}
	c.access.Unlock()
	if saved == nil || pasteboardArchiveSize(saved) > maxRestorePasteboardBytes {
		return
	}
	if wait > 0 {
		timer := time.NewTimer(wait)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-c.writerDone:
			return
		}
	}
	message, err := pasteboardMessage(saved, 0)
	if err == nil {
		c.send(message)
	}
}

func (c *Client) pasteboardToRestore() (*Clipboard, error) {
	c.access.Lock()
	cached, shared := c.keyboard.pasteboard, c.sharedClipboard
	c.access.Unlock()
	if shared && cached != nil && !cached.Promise {
		if pasteboardArchiveSize(cached) > maxRestorePasteboardBytes {
			return nil, nil
		}
		return restorableClipboard(cached), nil
	}
	waiter := make(chan *Clipboard, 1)
	c.access.Lock()
	c.keyboard.pasteboardWaiters = append(c.keyboard.pasteboardWaiters, waiter)
	c.access.Unlock()
	err := c.RequestClipboard()
	if err == nil {
		timer := time.NewTimer(pasteFetchTimeout)
		defer timer.Stop()
		select {
		case clipboard := <-waiter:
			if clipboard != nil {
				if pasteboardArchiveSize(clipboard) > maxRestorePasteboardBytes {
					return nil, nil
				}
				return restorableClipboard(clipboard), nil
			}
			err = E.New("rfb: the Mac's pasteboard is unreadable")
		case <-timer.C:
			err = E.New("rfb: no pasteboard in ", pasteFetchTimeout)
		case <-c.writerDone:
			err = E.New("rfb: session ended")
		}
	}
	c.access.Lock()
	if index := slices.Index(c.keyboard.pasteboardWaiters, waiter); index >= 0 {
		c.keyboard.pasteboardWaiters = slices.Delete(c.keyboard.pasteboardWaiters, index, index+1)
	}
	c.access.Unlock()
	return nil, err
}

func restorableClipboard(clipboard *Clipboard) *Clipboard {
	restorable := &Clipboard{}
	for _, item := range clipboard.Items {
		kept := ClipboardItem{Flavors: common.Filter(item.Flavors, func(flavor ClipboardFlavor) bool {
			return !flavor.Promise
		})}
		if len(kept.Flavors) > 0 {
			restorable.Items = append(restorable.Items, kept)
		}
	}
	return restorable
}

func (c *Client) isSharedClipboard() bool {
	c.access.Lock()
	shared := c.sharedClipboard
	c.access.Unlock()
	return shared
}

func (c *Client) recordOwnPasteboardEcho() {
	c.keyboard.echoMu.Lock()
	c.keyboard.ownPasteboardEchoes = append(c.keyboard.ownPasteboardEchoes, time.Now().Add(pasteEchoWindow))
	c.keyboard.echoMu.Unlock()
}

func (c *Client) expectOwnPasteboardEcho() {
	if c.isSharedClipboard() {
		c.recordOwnPasteboardEcho()
	}
}

func (c *Client) takeOwnPasteboardEchoLocked() bool {
	now := time.Now()
	c.keyboard.echoMu.Lock()
	defer c.keyboard.echoMu.Unlock()
	echoes := c.keyboard.ownPasteboardEchoes
	for len(echoes) > 0 && now.After(echoes[0]) {
		echoes = echoes[1:]
	}
	if len(echoes) == 0 {
		c.keyboard.ownPasteboardEchoes = nil
		return false
	}
	c.keyboard.ownPasteboardEchoes = echoes[1:]
	return true
}

func isTransientPasteboard(clipboard *Clipboard) bool {
	for _, item := range clipboard.Items {
		for _, flavor := range item.Flavors {
			if flavor.Type == typeTransient {
				return true
			}
		}
	}
	return false
}

func (c *Client) pasteboardReceived(clipboard *Clipboard) bool {
	return c.pasteboardReceivedWithSeq(clipboard, true, 0)
}

func (c *Client) pasteboardReceivedWithSeq(clipboard *Clipboard, notifyWaiters bool, seq uint64) bool {
	c.access.Lock()
	var waiters []chan *Clipboard
	if notifyWaiters {
		waiters = c.keyboard.pasteboardWaiters
		c.keyboard.pasteboardWaiters = nil
	}
	stale := seq != 0 && seq < c.keyboard.lastPasteboardSeq
	if !stale && seq != 0 {
		c.keyboard.lastPasteboardSeq = seq
	}
	transient := clipboard != nil && isTransientPasteboard(clipboard)
	if !transient && !stale {
		c.keyboard.pasteboard = clipboard
		if clipboard != nil && len(waiters) == 0 {
			c.clipboardGen.Add(1)
		}
	}
	if c.keyboard.paste != nil && clipboard != nil && len(waiters) == 0 && !transient && !stale {
		if c.keyboard.paste.restore != nil {
			c.keyboard.paste.restore.Stop()
		}
		c.keyboard.paste = nil
	}
	c.access.Unlock()
	for _, waiter := range waiters {
		waiter <- clipboard
	}
	return transient || stale || len(waiters) > 0
}
