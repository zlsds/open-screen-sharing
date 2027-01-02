package rfb

import (
	"bytes"
	"github.com/klauspost/compress/zlib"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"unicode/utf8"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

const (
	TypeUTF8PlainText  = "public.utf8-plain-text"
	typeUTF16PlainText = "public.utf16-plain-text"
	// ScreensharingAgent's SetPasteboard handler rejects a pasteboard whose compressed or
	// uncompressed size is above 100 MiB (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434,
	// UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3, sub_100019b98 0x100019c74..0x100019c8c).
	maximumPasteboard = 100 << 20
	// Messages above 64 KiB are routed off the interactive priority queue and
	// off the Client.Run read loop so multi-MB clipboards cannot HoL-block input.
	largeClipboardThreshold = 64 << 10
	maxQueuedAsyncClipboards = 4
)

var ErrClipboardSuperseded = errors.New("rfb: clipboard superseded")

type Clipboard struct {
	Items   []ClipboardItem
	Promise bool
}

type ClipboardItem struct {
	Flavors []ClipboardFlavor
}

type ClipboardFlavor struct {
	Type    string
	Tags    []ClipboardTag
	Data    []byte
	Promise bool
}

type ClipboardTag struct {
	Key   string
	Value string
}

type ClipboardProblem int

const (
	ClipboardUnreadable ClipboardProblem = iota + 1
	ClipboardNotRestored
)

func NewTextClipboard(text string) *Clipboard {
	if text == "" {
		return &Clipboard{}
	}
	return &Clipboard{Items: []ClipboardItem{{Flavors: []ClipboardFlavor{{Type: TypeUTF8PlainText, Data: []byte(text)}}}}}
}

func (c *Clipboard) Text() (string, bool) {
	for _, item := range c.Items {
		for _, flavor := range item.Flavors {
			if flavor.Type == TypeUTF8PlainText && !flavor.Promise {
				return string(flavor.Data), true
			}
		}
	}
	return "", false
}

func parsePasteboardArchive(archive []byte) (*Clipboard, error) {
	reader := &fieldReader{data: archive}
	counted := func(limit int) []byte {
		length := reader.take(4)
		if length == nil {
			return nil
		}
		size := binary.BigEndian.Uint32(length)
		if size > uint32(limit) {
			reader.err = E.New("rfb: pasteboard field of ", size, " bytes is over the ", limit, "-byte limit")
			return nil
		}
		return reader.take(int(size))
	}
	number := func() uint32 {
		value := reader.take(4)
		if value == nil {
			return 0
		}
		return binary.BigEndian.Uint32(value)
	}
	clipboard := &Clipboard{}
	for len(reader.data) > 0 && reader.err == nil {
		flavorCount := number()
		if flavorCount > 1024 {
			return nil, E.New("rfb: pasteboard item with ", flavorCount, " flavors, over the limit of 1024")
		}
		var item ClipboardItem
		if flavorCount > 0 && reader.err == nil {
			item.Flavors = make([]ClipboardFlavor, 0, min(int(flavorCount), len(reader.data)/16))
		}
		for i := 0; i < int(flavorCount) && reader.err == nil; i++ {
			var flavor ClipboardFlavor
			flavor.Type = string(counted(4096))
			number()
			tagCount := number()
			if tagCount > 256 {
				return nil, E.New("rfb: pasteboard flavor with ", tagCount, " tags, over the limit of 256")
			}
			if tagCount > 0 && reader.err == nil {
				flavor.Tags = make([]ClipboardTag, 0, min(int(tagCount), len(reader.data)/8))
			}
			for j := 0; j < int(tagCount) && reader.err == nil; j++ {
				key := string(counted(4096))
				value := string(counted(4096))
				flavor.Tags = append(flavor.Tags, ClipboardTag{Key: key, Value: value})
			}
			data := counted(maximumPasteboard)
			flavor.Promise = len(data) == 0
			if len(data) > 0 && flavor.Type == typeUTF16PlainText && len(data)%2 == 0 {
				flavor.Data = make([]byte, len(data))
				copyUTF16Order(flavor.Data, data)
			} else {
				flavor.Data = bytes.Clone(data)
			}
			item.Flavors = append(item.Flavors, flavor)
		}
		clipboard.Items = append(clipboard.Items, item)
	}
	if reader.err != nil {
		return nil, E.Cause(reader.err, "parse pasteboard")
	}
	return clipboard, nil
}

func pasteboardArchiveSize(clipboard *Clipboard) uint64 {
	if len(clipboard.Items) == 0 {
		return 4
	}
	var size uint64
	for _, item := range clipboard.Items {
		size += 4
		for _, flavor := range item.Flavors {
			size += 16 + uint64(len(flavor.Type)) + uint64(len(flavor.Data))
			for _, tag := range flavor.Tags {
				size += 8 + uint64(len(tag.Key)) + uint64(len(tag.Value))
			}
		}
	}
	return size
}

func buildPasteboardArchive(archive []byte, clipboard *Clipboard, size int) []byte {
	archive = slices.Grow(archive[:0], size)
	if len(clipboard.Items) == 0 {
		return binary.BigEndian.AppendUint32(archive, 0)
	}
	appendString := func(value string) {
		archive = binary.BigEndian.AppendUint32(archive, uint32(len(value)))
		archive = append(archive, value...)
	}
	for _, item := range clipboard.Items {
		archive = binary.BigEndian.AppendUint32(archive, uint32(len(item.Flavors)))
		for _, flavor := range item.Flavors {
			appendString(flavor.Type)
			archive = binary.BigEndian.AppendUint32(archive, 0)
			archive = binary.BigEndian.AppendUint32(archive, uint32(len(flavor.Tags)))
			for _, tag := range flavor.Tags {
				appendString(tag.Key)
				appendString(tag.Value)
			}
			data := flavor.Data
			archive = binary.BigEndian.AppendUint32(archive, uint32(len(data)))
			if flavor.Type == typeUTF16PlainText && len(data)%2 == 0 {
				start := len(archive)
				archive = archive[:start+len(data)]
				copyUTF16Order(archive[start:], data)
			} else {
				archive = append(archive, data...)
			}
		}
	}
	return archive
}

// ScreenSharing passes each flavor through CoreEndianFlipData('aevt', its OSType), which turns
// 'utxt' into big-endian UTF-16 on the wire (ScreenSharing 776.27, macOS 27.0.1 26A434,
// _CopyPasteboardEntries 0x1cc179428..0x1cc179454, _UnpackScrapDataWithFilter 0x1cc165b94..0x1cc165bb8).
func copyUTF16Order(dst, src []byte) {
	if binary.NativeEndian.Uint16([]byte{0, 1}) == 1 {
		copy(dst, src)
		return
	}
	const lowBytes = 0x00ff00ff00ff00ff
	for len(src) >= 8 {
		word := binary.LittleEndian.Uint64(src)
		binary.LittleEndian.PutUint64(dst, (word&lowBytes)<<8|(word>>8)&lowBytes)
		dst, src = dst[8:], src[8:]
	}
	for len(src) >= 2 {
		binary.NativeEndian.PutUint16(dst, binary.BigEndian.Uint16(src))
		dst, src = dst[2:], src[2:]
	}
}

type pasteboardInflater struct {
	input  bytes.Reader
	reader io.ReadCloser
}

var pasteboardInflaters = sync.Pool{New: func() any { return new(pasteboardInflater) }}

func inflatePasteboard(compressed []byte, size uint32) ([]byte, error) {
	if size == 0 {
		return nil, nil
	}
	inflater := pasteboardInflaters.Get().(*pasteboardInflater)
	defer func() {
		inflater.input.Reset(nil)
		pasteboardInflaters.Put(inflater)
	}()
	inflater.input.Reset(compressed)
	var err error
	if inflater.reader == nil {
		inflater.reader, err = zlib.NewReader(&inflater.input)
	} else {
		err = inflater.reader.(zlib.Resetter).Reset(&inflater.input, nil)
	}
	if err != nil {
		return nil, err
	}
	defer inflater.reader.Close()
	// Grow as needed so a small message claiming a large output cannot force
	// the full allocation before producing any data.
	capacity := min(int(size), max(64<<10, len(compressed)*8))
	archive := make([]byte, capacity)
	for read := 0; read < int(size); {
		if read == len(archive) {
			growth := min(len(archive), int(size)-read)
			archive = slices.Grow(archive, growth)[:read+growth]
		}
		n, err := inflater.reader.Read(archive[read:])
		read += n
		if err != nil {
			if err == io.EOF {
				if read == int(size) {
					return archive, nil
				}
				err = io.ErrUnexpectedEOF
			}
			return archive[:read], err
		}
	}
	return archive, nil
}

type pasteboardCompressor struct {
	archive      []byte
	output       bytes.Buffer
	writer       *zlib.Writer
	storedWriter *zlib.Writer
}

var pasteboardCompressors = sync.Pool{New: func() any {
	compressor := new(pasteboardCompressor)
	compressor.writer, _ = zlib.NewWriterLevel(&compressor.output, zlib.BestSpeed)
	compressor.storedWriter, _ = zlib.NewWriterLevel(&compressor.output, zlib.NoCompression)
	return compressor
}}

func isPrecompressedFlavor(flavorType string) bool {
	switch flavorType {
	case "public.png", "public.jpeg", "public.heic", "com.compuserve.gif", "org.webmproject.webp":
		return true
	default:
		return false
	}
}

func isPrecompressedClipboard(clipboard *Clipboard) bool {
	if clipboard == nil {
		return false
	}
	var totalData, precompressedData uint64
	for _, item := range clipboard.Items {
		for _, flavor := range item.Flavors {
			n := uint64(len(flavor.Data))
			totalData += n
			if isPrecompressedFlavor(flavor.Type) {
				precompressedData += n
			}
		}
	}
	return totalData > 0 && precompressedData*2 > totalData
}

func appendCompressedPasteboard(message []byte, clipboard *Clipboard, archiveSize, limit int) ([]byte, int, error) {
	compressor := pasteboardCompressors.Get().(*pasteboardCompressor)
	defer func() {
		if cap(compressor.archive) > 4<<20 {
			compressor.archive = nil
		}
		if compressor.output.Cap() > 1<<20 {
			compressor.output = bytes.Buffer{}
		}
		pasteboardCompressors.Put(compressor)
	}()
	compressor.archive = buildPasteboardArchive(compressor.archive, clipboard, archiveSize)
	output := &compressor.output
	output.Reset()
	initialWriter := compressor.writer
	if isPrecompressedClipboard(clipboard) {
		initialWriter = compressor.storedWriter
	}
	initialWriter.Reset(output)
	writer := initialWriter
	for {
		if _, err := writer.Write(compressor.archive); err != nil {
			return nil, 0, err
		}
		// Apple pasteboard messages carry a sync-flushed zlib stream.
		if err := writer.Flush(); err != nil {
			return nil, 0, err
		}
		if output.Len() <= limit {
			return append(message, output.Bytes()...), output.Len(), nil
		}
		if writer != initialWriter {
			return nil, output.Len(), nil
		}
		// Keep payloads that fit the wire limit with stronger compression usable.
		output.Reset()
		writer, _ = zlib.NewWriterLevel(output, zlib.BestCompression)
	}
}

func pasteboardMessage(clipboard *Clipboard, echo uint32) ([]byte, error) {
	size := pasteboardArchiveSize(clipboard)
	if size > maximumPasteboard {
		return nil, E.New("rfb: pasteboard of ", size, " bytes is over the 100 MiB limit")
	}
	header := [16]byte{0x1f, 0, boolByte(clipboard.Promise), 0}
	binary.BigEndian.PutUint32(header[4:], echo)
	binary.BigEndian.PutUint32(header[8:], uint32(size))
	message, compressedSize, err := appendCompressedPasteboard(header[:], clipboard, int(size), maximumPasteboard)
	if err != nil {
		return nil, err
	}
	if compressedSize > maximumPasteboard {
		return nil, E.New("rfb: pasteboard of ", compressedSize, " compressed bytes is over the 100 MiB limit")
	}
	binary.BigEndian.PutUint32(message[12:], uint32(compressedSize))
	return message, nil
}

type clipboardSendTask struct {
	message    []byte
	restore    *Clipboard
	restoreGen uint64
	localGen   uint64
	apple      bool
	done       chan error
}

func finishClipboardSendTask(task *clipboardSendTask, err error) {
	if task != nil && task.done != nil {
		task.done <- err
	}
}

type clipboardSendState struct {
	mu      sync.Mutex
	pending *clipboardSendTask
	running bool
	closed  bool
	wake    chan struct{}
	done    chan struct{}
}

func (c *Client) enqueueBulkClipboard(task clipboardSendTask) {
	c.clipboardSend.mu.Lock()
	if c.clipboardSend.closed || c.closed.Load() || c.outbox == nil {
		c.clipboardSend.mu.Unlock()
		finishClipboardSendTask(&task, net.ErrClosed)
		return
	}
	prev := c.clipboardSend.pending
	c.clipboardSend.pending = &task
	if !c.clipboardSend.running {
		c.clipboardSend.running = true
		if c.clipboardSend.wake == nil {
			c.clipboardSend.wake = make(chan struct{}, 1)
		}
		c.clipboardSend.done = make(chan struct{})
		go c.runClipboardSender(c.clipboardSend.done)
	}
	wake := c.clipboardSend.wake
	c.clipboardSend.mu.Unlock()
	finishClipboardSendTask(prev, ErrClipboardSuperseded)
	select {
	case wake <- struct{}{}:
	default:
	}
}

func (c *Client) cancelPendingBulkClipboard() {
	c.clipboardSend.mu.Lock()
	prev := c.clipboardSend.pending
	c.clipboardSend.pending = nil
	c.clipboardSend.mu.Unlock()
	finishClipboardSendTask(prev, ErrClipboardSuperseded)
}

func (c *Client) stopClipboardSender() chan struct{} {
	c.clipboardSend.mu.Lock()
	c.clipboardSend.closed = true
	prev := c.clipboardSend.pending
	c.clipboardSend.pending = nil
	wake := c.clipboardSend.wake
	var done chan struct{}
	if c.clipboardSend.running {
		done = c.clipboardSend.done
	}
	c.clipboardSend.mu.Unlock()
	finishClipboardSendTask(prev, net.ErrClosed)
	if wake != nil {
		select {
		case wake <- struct{}{}:
		default:
		}
	}
	return done
}

func (c *Client) runClipboardSender(done chan struct{}) {
	defer close(done)
	var ctxDone <-chan struct{}
	if c.ctx != nil {
		ctxDone = c.ctx.Done()
	}
	for {
		c.clipboardSend.mu.Lock()
		for c.clipboardSend.pending == nil && !c.clipboardSend.closed {
			wake := c.clipboardSend.wake
			c.clipboardSend.mu.Unlock()
			select {
			case <-wake:
			case <-ctxDone:
				c.clipboardSend.mu.Lock()
				prev := c.clipboardSend.pending
				c.clipboardSend.pending = nil
				c.clipboardSend.running = false
				c.clipboardSend.mu.Unlock()
				finishClipboardSendTask(prev, net.ErrClosed)
				return
			}
			c.clipboardSend.mu.Lock()
		}
		if c.clipboardSend.closed {
			prev := c.clipboardSend.pending
			c.clipboardSend.pending = nil
			c.clipboardSend.running = false
			c.clipboardSend.mu.Unlock()
			finishClipboardSendTask(prev, net.ErrClosed)
			return
		}
		task := *c.clipboardSend.pending
		c.clipboardSend.pending = nil
		c.clipboardSend.mu.Unlock()

		c.executeBulkClipboardTask(task)
	}
}

func (c *Client) executeBulkClipboardTask(task clipboardSendTask) {
	var resultErr error
	defer func() {
		finishClipboardSendTask(&task, resultErr)
	}()
	message := task.message
	var shouldSend func() bool
	var dropped atomic.Bool
	shared := task.apple && c.isSharedClipboard()
	if task.restore != nil {
		if c.clipboardGen.Load() != task.restoreGen || c.closed.Load() {
			return
		}
		var err error
		message, err = pasteboardMessage(task.restore, 0)
		if err != nil {
			c.logger.Warn("restore pasteboard", "error", err)
			resultErr = err
			return
		}
		if c.clipboardGen.Load() != task.restoreGen || c.closed.Load() {
			return
		}
		gen := task.restoreGen
		shouldSend = func() bool {
			if c.clipboardGen.Load() != gen {
				dropped.Store(true)
				return false
			}
			if shared {
				c.recordOwnPasteboardEcho()
			}
			return true
		}
	} else if task.localGen != 0 {
		if c.closed.Load() {
			resultErr = net.ErrClosed
			return
		}
		if c.localClipboardGen.Load() != task.localGen {
			resultErr = ErrClipboardSuperseded
			return
		}
		localGen := task.localGen
		shouldSend = func() bool {
			if c.localClipboardGen.Load() != localGen {
				dropped.Store(true)
				return false
			}
			if shared {
				c.recordOwnPasteboardEcho()
			}
			return true
		}
	} else if shared {
		c.recordOwnPasteboardEcho()
	}
	err := c.outbox.PushWaitIf(message, shouldSend)
	if err == nil && dropped.Load() && task.localGen != 0 {
		err = ErrClipboardSuperseded
	}
	resultErr = err
	if err != nil && !errors.Is(err, ErrClipboardSuperseded) && !c.closed.Load() {
		if task.restore != nil {
			c.logger.Warn("restore pasteboard", "error", err)
		} else {
			c.logger.Warn("set pasteboard", "error", err)
		}
	}
}

type clipboardRecvTask struct {
	compressed   []byte
	uncompressed uint32
	promise      bool
	seq          uint64
}

type clipboardRecvState struct {
	mu      sync.Mutex
	queue   []clipboardRecvTask
	running bool
	busy    bool
	closed  bool
	wake    chan struct{}
	done    chan struct{}
}

func (c *Client) hasAsyncPasteboardWork() bool {
	c.clipboardRecv.mu.Lock()
	busy := c.clipboardRecv.busy || len(c.clipboardRecv.queue) > 0
	c.clipboardRecv.mu.Unlock()
	return busy
}

func (c *Client) enqueueAsyncPasteboard(task clipboardRecvTask) {
	c.clipboardRecv.mu.Lock()
	if c.clipboardRecv.closed || c.closed.Load() {
		c.clipboardRecv.mu.Unlock()
		return
	}
	if len(c.clipboardRecv.queue) >= maxQueuedAsyncClipboards {
		c.clipboardRecv.queue = c.clipboardRecv.queue[1:]
	}
	c.clipboardRecv.queue = append(c.clipboardRecv.queue, task)
	if !c.clipboardRecv.running {
		c.clipboardRecv.running = true
		if c.clipboardRecv.wake == nil {
			c.clipboardRecv.wake = make(chan struct{}, 1)
		}
		c.clipboardRecv.done = make(chan struct{})
		go c.runClipboardReceiver(c.clipboardRecv.done)
	}
	wake := c.clipboardRecv.wake
	c.clipboardRecv.mu.Unlock()
	select {
	case wake <- struct{}{}:
	default:
	}
}

func (c *Client) stopClipboardReceiver() {
	c.clipboardRecv.mu.Lock()
	c.clipboardRecv.closed = true
	c.clipboardRecv.queue = nil
	wake := c.clipboardRecv.wake
	c.clipboardRecv.mu.Unlock()
	if wake != nil {
		select {
		case wake <- struct{}{}:
		default:
		}
	}
}

func (c *Client) runClipboardReceiver(done chan struct{}) {
	defer close(done)
	var ctxDone <-chan struct{}
	if c.ctx != nil {
		ctxDone = c.ctx.Done()
	}
	for {
		c.clipboardRecv.mu.Lock()
		for len(c.clipboardRecv.queue) == 0 && !c.clipboardRecv.closed {
			wake := c.clipboardRecv.wake
			c.clipboardRecv.mu.Unlock()
			select {
			case <-wake:
			case <-ctxDone:
				c.clipboardRecv.mu.Lock()
				c.clipboardRecv.queue = nil
				c.clipboardRecv.busy = false
				c.clipboardRecv.running = false
				c.clipboardRecv.mu.Unlock()
				return
			}
			c.clipboardRecv.mu.Lock()
		}
		if c.clipboardRecv.closed {
			c.clipboardRecv.queue = nil
			c.clipboardRecv.busy = false
			c.clipboardRecv.running = false
			c.clipboardRecv.mu.Unlock()
			return
		}
		task := c.clipboardRecv.queue[0]
		c.clipboardRecv.queue = c.clipboardRecv.queue[1:]
		c.clipboardRecv.busy = true
		c.clipboardRecv.mu.Unlock()

		c.processAsyncPasteboard(task)

		c.clipboardRecv.mu.Lock()
		c.clipboardRecv.busy = false
		c.clipboardRecv.mu.Unlock()
	}
}

func (c *Client) processAsyncPasteboard(task clipboardRecvTask) {
	if c.closed.Load() {
		return
	}
	archive, err := inflatePasteboard(task.compressed, task.uncompressed)
	if c.closed.Load() {
		return
	}
	if err != nil {
		c.logger.Warn("inflate pasteboard", "error", err)
		c.pasteboardReceivedWithSeq(nil, false, task.seq)
		if !c.closed.Load() {
			c.handler.ClipboardFailed(ClipboardUnreadable, E.Cause(err, "inflate pasteboard"))
		}
		return
	}
	clipboard, err := parsePasteboardArchive(archive)
	if c.closed.Load() {
		return
	}
	if err != nil {
		c.logger.Warn("unreadable pasteboard", "error", err)
		c.pasteboardReceivedWithSeq(nil, false, task.seq)
		if !c.closed.Load() {
			c.handler.ClipboardFailed(ClipboardUnreadable, err)
		}
		return
	}
	clipboard.Promise = task.promise
	if !c.pasteboardReceivedWithSeq(clipboard, false, task.seq) && !c.closed.Load() {
		c.handler.ClipboardReceived(clipboard)
	}
}

func (c *Client) receivePasteboard() error {
	header, err := c.stream.bytes(15)
	if err != nil {
		return err
	}
	promise := header[1]&1 != 0
	uncompressed := binary.BigEndian.Uint32(header[7:])
	compressedSize := binary.BigEndian.Uint32(header[11:])
	if uncompressed > maximumPasteboard || compressedSize > maximumPasteboard {
		return E.New("rfb: pasteboard of ", uncompressed, " bytes, ", compressedSize, " compressed, is over the 100 MiB limit")
	}
	compressed, err := c.stream.bytes(int(compressedSize))
	if err != nil {
		return err
	}
	c.access.Lock()
	c.keyboard.nextPasteboardSeq++
	seq := c.keyboard.nextPasteboardSeq
	hasWaiters := len(c.keyboard.pasteboardWaiters) > 0
	c.access.Unlock()
	if !hasWaiters && (compressedSize > largeClipboardThreshold || c.hasAsyncPasteboardWork()) {
		c.enqueueAsyncPasteboard(clipboardRecvTask{
			compressed:   compressed,
			uncompressed: uncompressed,
			promise:      promise,
			seq:          seq,
		})
		return c.afterUpdate()
	}
	archive, err := inflatePasteboard(compressed, uncompressed)
	if err != nil {
		return E.Cause(err, "inflate pasteboard")
	}
	clipboard, err := parsePasteboardArchive(archive)
	if err != nil {
		c.logger.Warn("unreadable pasteboard", "error", err)
		c.pasteboardReceivedWithSeq(nil, true, seq)
		c.handler.ClipboardFailed(ClipboardUnreadable, err)
		return c.afterUpdate()
	}
	clipboard.Promise = promise
	if !c.pasteboardReceivedWithSeq(clipboard, true, seq) {
		c.handler.ClipboardReceived(clipboard)
	}
	return c.afterUpdate()
}

func (c *Client) RequestClipboard() error {
	if c.info.Dialect != DialectApple {
		return E.New("rfb: only a Mac can be asked for its pasteboard")
	}
	c.access.Lock()
	c.clipboardEcho++
	echo := c.clipboardEcho
	c.access.Unlock()
	message := []byte{0x0b, 0, 0, 0}
	return c.send(binary.BigEndian.AppendUint32(message, echo))
}

func (c *Client) SetSharedClipboard(enabled bool) error {
	if c.info.Dialect != DialectApple {
		return E.New("rfb: only a Mac shares its pasteboard")
	}
	c.enqueueKeyboard(func() {
		c.access.Lock()
		c.sharedClipboard = enabled
		c.access.Unlock()
		err := c.send(autoPasteboardMessage(enabled))
		if err == nil && enabled {
			err = c.RequestClipboard()
		}
		if err != nil {
			c.logger.Warn("share pasteboard", "error", err)
		}
	})
	return nil
}

func (c *Client) SetClipboard(clipboard *Clipboard) error {
	return c.setClipboard(clipboard, false)
}

// SetClipboardSync sends the clipboard and, when the payload is routed through
// the bulk queue (>64 KiB), waits until outbox.Writer has finished writing it
// to the wire (and for <=64 KiB payloads, waits until it has been pushed to the
// priority queue ahead of any subsequent key events).
func (c *Client) SetClipboardSync(clipboard *Clipboard) error {
	return c.setClipboard(clipboard, true)
}

func (c *Client) setClipboard(clipboard *Clipboard, syncSend bool) error {
	if c.info.Dialect != DialectApple {
		text, found := clipboard.Text()
		if !found {
			return E.New("rfb: the clipboard has no text, and the server takes only text")
		}
		encoded, err := encodeLatin1(text)
		if err != nil {
			return err
		}
		message := clientCutTextMessage(encoded)
		c.clipboardGen.Add(1)
		localGen := c.localClipboardGen.Add(1)
		if len(message) > largeClipboardThreshold {
			var done chan error
			if syncSend {
				done = make(chan error, 1)
			}
			c.enqueueBulkClipboard(clipboardSendTask{message: message, localGen: localGen, done: done})
			if syncSend {
				return <-done
			}
			return nil
		}
		c.cancelPendingBulkClipboard()
		return c.send(message)
	}
	message, err := pasteboardMessage(clipboard, 0)
	if err != nil {
		return err
	}
	large := len(message) > largeClipboardThreshold
	var done chan error
	if syncSend {
		done = make(chan error, 1)
	}
	c.enqueueKeyboard(func() {
		c.access.Lock()
		c.clipboardGen.Add(1)
		localGen := c.localClipboardGen.Add(1)
		restorable := restorableClipboard(clipboard)
		if c.keyboard.paste != nil {
			c.keyboard.paste.saved = restorable
		}
		c.keyboard.pasteboard = restorable
		c.access.Unlock()
		if large {
			c.enqueueBulkClipboard(clipboardSendTask{message: message, localGen: localGen, apple: true, done: done})
			return
		}
		c.cancelPendingBulkClipboard()
		c.expectOwnPasteboardEcho()
		sendErr := c.send(message)
		if sendErr != nil {
			c.logger.Warn("set pasteboard", "error", sendErr)
		}
		if done != nil {
			done <- sendErr
		}
	})
	if syncSend {
		return <-done
	}
	return nil
}

func (c *Client) receiveCutText() error {
	header, err := c.stream.bytes(7)
	if err != nil {
		return err
	}
	length := int32(binary.BigEndian.Uint32(header[3:]))
	if length < 0 {
		extended := uint64(-int64(length))
		if extended > maximumPasteboard {
			return E.New("rfb: extended cut text of ", extended, " bytes is over the 100 MiB limit")
		}
		return c.stream.discard(int(extended))
	}
	if length > maximumPasteboard {
		return E.New("rfb: cut text of ", length, " bytes is over the 100 MiB limit")
	}
	text, err := c.stream.bytes(int(length))
	if err != nil {
		return err
	}
	c.handler.ClipboardReceived(NewTextClipboard(decodeLatin1(text)))
	return nil
}

func decodeLatin1(text []byte) string {
	return string(common.Map(text, func(value byte) rune {
		return rune(value)
	}))
}

func encodeLatin1(text string) ([]byte, error) {
	encoded := make([]byte, 0, len(text))
	for len(text) > 0 {
		value, size := utf8.DecodeRuneInString(text)
		text = text[size:]
		if value > 0xff {
			return nil, E.New("rfb: the server's clipboard takes only Latin-1 text, not ", strconv.QuoteRune(value))
		}
		encoded = append(encoded, byte(value))
	}
	return encoded, nil
}
