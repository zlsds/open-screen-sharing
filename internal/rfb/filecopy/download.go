package filecopy

import (
	"github.com/klauspost/compress/zlib"
	"context"
	"io"
	"io/fs"
	"strconv"
	"strings"
	"sync"
	"time"

	E "github.com/sagernet/sing/common/exceptions"
)

type Kind int

const (
	File Kind = iota
	Folder
	Link
)

type Item struct {
	Path       string
	Kind       Kind
	Mode       fs.FileMode
	Modified   time.Time
	Accessed   time.Time
	LinkTarget string
}

const (
	maximumUncompressedSize = 16 << 20
	queuedMessageOverhead   = 64
)

var (
	maximumQueuedDownloadBytes    = 32 << 20
	maximumQueuedDownloadMessages = 1024
	downloadQueueWaitTimeout      = 2 * time.Second
)

type received struct {
	command uint16
	body    []byte
	buf     *packetBuffer
	charged int
}

type download struct {
	transfer *Transfer
	source   string
	receiver *directoryReceiver

	queueMu          sync.Mutex
	queueCond        *sync.Cond
	queue            []received
	queueHead        int
	queuedBytes      int
	maxQueueBytes    int
	maxQueueMessages int
	queueWait        time.Duration
	queueClosed      bool
	queueOverflow    bool

	folders           []string
	rootName          string
	itemPath          string
	writer            io.WriteCloser
	dataRemaining     uint64
	resourceRemaining uint64
	inflater          *inflater
	output            []byte
}

func (m *Manager) Download(ctx context.Context, source string, directory string, onProgress func(Progress)) (*Transfer, error) {
	if !strings.HasPrefix(source, "/") {
		return nil, E.New("filecopy: source ", strconv.Quote(source), " is not an absolute path")
	}
	job := &download{
		source:           source,
		receiver:         &directoryReceiver{directory: directory},
		maxQueueBytes:    maximumQueuedDownloadBytes,
		maxQueueMessages: maximumQueuedDownloadMessages,
		queueWait:        downloadQueueWaitTimeout,
		folders:          []string{""},
	}
	job.queueCond = sync.NewCond(&job.queueMu)
	transfer := newTransfer(m, FromMac, onProgress)
	transfer.handler = job
	job.transfer = transfer
	err := m.register(transfer)
	if err != nil {
		return nil, err
	}
	m.updatePacing()
	go transfer.notifyProgress()
	go job.run(ctx)
	return transfer, nil
}

func (d *download) onHalt() {
	d.queueMu.Lock()
	d.queueClosed = true
	d.queueCond.Broadcast()
	d.queueMu.Unlock()
}

func (d *download) handle(command uint16, body []byte, buf *packetBuffer) {
	bufCap := 0
	if buf != nil {
		bufCap = cap(buf.data)
	}
	size := max(len(body), bufCap) + queuedMessageOverhead
	d.queueMu.Lock()
	if d.queueClosed || d.transfer.stopped() {
		d.queueMu.Unlock()
		putPacketBuffer(buf)
		return
	}
	limit := d.maxQueueBytes
	if limit <= 0 {
		limit = maximumQueuedDownloadBytes
	}
	maxMessages := d.maxQueueMessages
	if maxMessages <= 0 {
		maxMessages = maximumQueuedDownloadMessages
	}
	queuedCount := len(d.queue) - d.queueHead
	if (d.queuedBytes+size > limit || queuedCount >= maxMessages) && size <= limit && d.queueWait > 0 {
		// Briefly apply TCP backpressure for slow destination disks (e.g. SMB/HDD)
		// without letting a paused or wedged transfer block the RFB reader forever.
		timedOut := false
		timer := time.AfterFunc(d.queueWait, func() {
			d.queueMu.Lock()
			timedOut = true
			d.queueCond.Broadcast()
			d.queueMu.Unlock()
		})
		for !d.queueClosed && !d.transfer.stopped() && !timedOut &&
			(d.queuedBytes+size > limit || len(d.queue)-d.queueHead >= maxMessages) {
			d.queueCond.Wait()
		}
		timer.Stop()
		if d.queueClosed || d.transfer.stopped() {
			d.queueMu.Unlock()
			putPacketBuffer(buf)
			return
		}
		queuedCount = len(d.queue) - d.queueHead
	}
	if d.queuedBytes+size > limit || queuedCount >= maxMessages {
		d.queueClosed = true
		d.queueOverflow = true
		d.queueMu.Unlock()
		putPacketBuffer(buf)
		if queuedCount >= maxMessages {
			d.transfer.halt(E.New("filecopy: download queue exceeded ", maxMessages, " messages"))
		} else {
			d.transfer.halt(E.New("filecopy: download queue exceeded ", limit, " bytes"))
		}
		return
	}
	if d.queueHead > 0 && len(d.queue) == cap(d.queue) {
		remaining := copy(d.queue, d.queue[d.queueHead:])
		clear(d.queue[remaining:])
		d.queue = d.queue[:remaining]
		d.queueHead = 0
	}
	d.queue = append(d.queue, received{command: command, body: body, buf: buf, charged: size})
	d.queuedBytes += size
	d.queueCond.Signal()
	d.queueMu.Unlock()
}

func (d *download) nextMessage() (received, bool) {
	d.queueMu.Lock()
	defer d.queueMu.Unlock()
	for d.queueHead == len(d.queue) {
		if d.transfer.stopped() {
			return received{}, false
		}
		d.queueCond.Wait()
	}
	if d.transfer.stopped() {
		return received{}, false
	}
	msg := d.queue[d.queueHead]
	d.queue[d.queueHead] = received{}
	d.queueHead++
	d.queuedBytes -= msg.charged
	if d.queueHead == len(d.queue) {
		d.queueHead = 0
		d.queue = d.queue[:0]
	}
	d.queueCond.Broadcast()
	return msg, true
}

func (d *download) drainMessages() {
	d.queueMu.Lock()
	d.queueClosed = true
	for i := d.queueHead; i < len(d.queue); i++ {
		putPacketBuffer(d.queue[i].buf)
		d.queue[i] = received{}
	}
	d.queue = nil
	d.queueHead = 0
	d.queuedBytes = 0
	d.queueCond.Broadcast()
	d.queueMu.Unlock()
}

func (d *download) run(ctx context.Context) {
	stop := context.AfterFunc(ctx, func() {
		d.transfer.Cancel()
	})
	err := d.receive()
	stop()
	d.drainMessages()
	if d.writer != nil {
		d.writer.Close()
		d.writer = nil
	}
	err = E.Errors(err, d.receiver.Finish(err))
	d.transfer.finish(Result{Name: d.rootName}, err)
}

func (d *download) receive() error {
	err := d.transfer.start(startMessage(commandStartSend, d.transfer.session, startSendImmediately, d.source))
	if err != nil {
		return err
	}
	for {
		message, ok := d.nextMessage()
		if !ok {
			d.queueMu.Lock()
			overflow := d.queueOverflow
			d.queueMu.Unlock()
			if overflow {
				d.transfer.stopRemote()
			}
			return d.transfer.stopError
		}
		var finished bool
		finished, err = d.process(message)
		putPacketBuffer(message.buf)
		if finished {
			return err
		}
		if err != nil {
			if d.transfer.halt(err) {
				d.transfer.stopRemote()
			}
			return err
		}
	}
}

func remainingBytesCapped(data, resource, capVal uint64) uint64 {
	if data >= capVal || resource >= capVal {
		return capVal
	}
	return min(data+resource, capVal)
}

func (d *download) process(message received) (bool, error) {
	switch message.command {
	case commandItemInfo:
		info, err := parseItemInfo(message.body)
		if err != nil {
			return false, err
		}
		d.transfer.update(func(progress *Progress) {
			progress.Total = int64(info.logical)
		})
	case commandNewItem:
		return false, d.newItem(message.body)
	case commandData:
		data, err := parseData(message.body)
		if err != nil {
			return false, err
		}
		return false, d.write(data)
	case commandCompressedData:
		compressed, err := parseCompressedData(message.body)
		if err != nil {
			return false, err
		}
		limit := remainingBytesCapped(d.dataRemaining, d.resourceRemaining, maximumUncompressedSize)
		if uint64(compressed.uncompressedSize) > limit {
			return false, E.New("filecopy: compressed data expands to ", compressed.uncompressedSize, " bytes, more than the ", limit, " bytes allowed")
		}
		if d.inflater == nil {
			d.inflater = &inflater{}
		}
		d.output, err = d.inflater.inflate(compressed.data, int(compressed.uncompressedSize), d.output)
		if err != nil {
			return false, err
		}
		return false, d.write(d.output)
	case commandEnd:
		status := parseEnd(message.body)
		if status != 0 {
			return true, &SourceError{Status: status}
		}
		if d.dataRemaining > 0 || d.resourceRemaining > 0 {
			return true, E.New("filecopy: ", d.itemPath, " ended ", d.dataRemaining, " data and ", d.resourceRemaining, " resource bytes short")
		}
		if d.rootName == "" {
			return true, E.New("filecopy: the Mac sent no item")
		}
		return true, nil
	}
	return false, nil
}

func (d *download) newItem(body []byte) error {
	if d.dataRemaining > 0 || d.resourceRemaining > 0 {
		return E.New("filecopy: ", d.itemPath, " is missing ", d.dataRemaining, " data and ", d.resourceRemaining, " resource bytes")
	}
	wire, err := parseNewItem(body)
	if err != nil {
		return err
	}
	item := Item{
		Mode:     fileModeFromPOSIX(wire.mode),
		Modified: wire.modified,
		Accessed: wire.accessed,
	}
	name := wire.name
	switch wire.itemType {
	case itemTypeFile:
		item.Kind = File
		name = carbonName(name)
	case itemTypeFolder:
		item.Kind = Folder
		name = carbonName(name)
	case itemTypeLink:
		item.Kind = Link
		item.LinkTarget = wire.linkTarget
	default:
		return E.New("filecopy: unknown item type ", wire.itemType)
	}
	if name == "." || name == ".." || strings.ContainsAny(name, "/\x00") {
		return E.New("filecopy: invalid item name ", strconv.Quote(name))
	}
	level := int(wire.level)
	if level >= len(d.folders) || (level == 0 && d.rootName != "") {
		return E.New("filecopy: item ", strconv.Quote(name), " at level ", level, " outside its folder")
	}
	item.Path = name
	if level > 0 {
		item.Path = d.folders[level] + "/" + name
	}
	d.folders = d.folders[:level+1]
	if item.Kind == Folder {
		d.folders = append(d.folders, item.Path)
	}
	if level == 0 {
		d.rootName = name
	}
	d.itemPath = item.Path
	var linkSize int64
	if item.Kind == Link {
		linkSize = int64(wire.dataSize)
	}
	d.transfer.update(func(progress *Progress) {
		progress.Item = item.Path
		progress.Transferred += linkSize
	})
	writer, err := d.receiver.Item(item)
	if err != nil {
		return err
	}
	if item.Kind != File {
		return nil
	}
	d.writer = writer
	d.dataRemaining = wire.dataSize
	d.resourceRemaining = wire.resourceForkSize
	if d.dataRemaining == 0 {
		return d.closeWriter()
	}
	return nil
}

func (d *download) write(data []byte) error {
	length := len(data)
	for len(data) > 0 {
		switch {
		case d.dataRemaining > 0:
			n := min(uint64(len(data)), d.dataRemaining)
			_, err := d.writer.Write(data[:n])
			if err != nil {
				return err
			}
			d.dataRemaining -= n
			data = data[n:]
			if d.dataRemaining == 0 {
				err = d.closeWriter()
				if err != nil {
					return err
				}
			}
		case d.resourceRemaining > 0:
			n := min(uint64(len(data)), d.resourceRemaining)
			d.resourceRemaining -= n
			data = data[n:]
		default:
			return E.New("filecopy: ", len(data), " bytes more than ", d.itemPath, " holds")
		}
	}
	d.transfer.update(func(progress *Progress) {
		progress.Transferred += int64(length)
	})
	return nil
}

func (d *download) closeWriter() error {
	err := d.writer.Close()
	d.writer = nil
	return err
}

// SSFileCopySender reuses one zlib stream for every command 103: it initializes the stream
// once at level 9 and calls deflate with Z_SYNC_FLUSH (2) (SSFileCopySender 756.36.5.2,
// macOS 27.0.1 26A434, UUID ED0F67AF-49DE-30F6-8611-CFB982CE83CD,
// sub_100003d40 0x100004180..0x1000041c0, 0x100004278..0x10000429c, 0x10000445c..0x100004464,
// 0x1000044bc..0x1000044c0).
type inflater struct {
	input  []byte
	offset int
	reader io.Reader
}

func (f *inflater) Read(p []byte) (int, error) {
	if f.offset == len(f.input) {
		return 0, io.ErrUnexpectedEOF
	}
	n := copy(p, f.input[f.offset:])
	f.offset += n
	return n, nil
}

func (f *inflater) ReadByte() (byte, error) {
	if f.offset == len(f.input) {
		return 0, io.ErrUnexpectedEOF
	}
	f.offset++
	return f.input[f.offset-1], nil
}

func (f *inflater) inflate(compressed []byte, size int, output []byte) ([]byte, error) {
	f.input = append(f.input[:copy(f.input, f.input[f.offset:])], compressed...)
	f.offset = 0
	if f.reader == nil {
		reader, err := zlib.NewReader(f)
		if err != nil {
			return nil, err
		}
		f.reader = reader
	}
	if cap(output) < size {
		output = make([]byte, size)
	}
	output = output[:size]
	_, err := io.ReadFull(f.reader, output)
	if err != nil {
		return nil, E.Cause(err, "filecopy: inflate")
	}
	return output, nil
}
