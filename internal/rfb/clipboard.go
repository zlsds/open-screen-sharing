package rfb

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"io"
	"slices"
	"strconv"
	"sync"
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
)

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
	archive []byte
	output  bytes.Buffer
	writer  *zlib.Writer
}

var pasteboardCompressors = sync.Pool{New: func() any {
	compressor := new(pasteboardCompressor)
	compressor.writer, _ = zlib.NewWriterLevel(&compressor.output, zlib.BestSpeed)
	return compressor
}}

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
	compressor.writer.Reset(output)
	writer := compressor.writer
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
		if writer != compressor.writer {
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
	archive, err := inflatePasteboard(compressed, uncompressed)
	if err != nil {
		return E.Cause(err, "inflate pasteboard")
	}
	clipboard, err := parsePasteboardArchive(archive)
	if err != nil {
		c.logger.Warn("unreadable pasteboard", "error", err)
		c.pasteboardReceived(nil)
		c.handler.ClipboardFailed(ClipboardUnreadable, err)
		return c.afterUpdate()
	}
	clipboard.Promise = promise
	if !c.pasteboardReceived(clipboard) {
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
	if c.info.Dialect != DialectApple {
		text, found := clipboard.Text()
		if !found {
			return E.New("rfb: the clipboard has no text, and the server takes only text")
		}
		encoded, err := encodeLatin1(text)
		if err != nil {
			return err
		}
		return c.send(clientCutTextMessage(encoded))
	}
	message, err := pasteboardMessage(clipboard, 0)
	if err != nil {
		return err
	}
	c.enqueueKeyboard(func() {
		c.access.Lock()
		restorable := restorableClipboard(clipboard)
		if c.keyboard.paste != nil {
			c.keyboard.paste.saved = restorable
		}
		c.keyboard.pasteboard = restorable
		c.access.Unlock()
		c.expectOwnPasteboardEcho()
		sendErr := c.send(message)
		if sendErr != nil {
			c.logger.Warn("set pasteboard", "error", sendErr)
		}
	})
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
