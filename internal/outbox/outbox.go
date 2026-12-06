package outbox

import (
	"context"
	"io"
	"net"
	"slices"
	"sync"
	"sync/atomic"
)

const (
	writeChunk          = 64 << 10
	maxRetainedMessages = 1024
	maxRetainedWire     = 256 << 10
)

var waiterPool = sync.Pool{
	New: func() any { return make(chan error, 1) },
}

type Outbox struct {
	access        sync.Mutex
	messages      [][]byte
	waiters       []chan error
	pendingMotion bool
	wake          chan struct{}
	closed        bool
	err           error
}

func New() *Outbox {
	return &Outbox{wake: make(chan struct{}, 1)}
}

func (o *Outbox) PushWait(message []byte) error {
	written := waiterPool.Get().(chan error)
	o.access.Lock()
	if o.closed {
		err := o.err
		o.access.Unlock()
		waiterPool.Put(written)
		if err == nil {
			err = net.ErrClosed
		}
		return err
	}
	wake := len(o.messages) == 0
	o.messages = append(o.messages, message)
	o.waiters = append(o.waiters, written)
	o.pendingMotion = false
	o.access.Unlock()
	if wake {
		o.signal()
	}
	err := <-written
	waiterPool.Put(written)
	return err
}

func (o *Outbox) Push(message []byte, motion bool) error {
	o.access.Lock()
	if o.closed {
		err := o.err
		o.access.Unlock()
		if err == nil {
			err = net.ErrClosed
		}
		return err
	}
	wake := len(o.messages) == 0
	if motion && o.pendingMotion {
		o.messages[len(o.messages)-1] = message
	} else {
		o.messages = append(o.messages, message)
		o.pendingMotion = motion
	}
	o.access.Unlock()
	if wake {
		o.signal()
	}
	return nil
}

func (o *Outbox) Close(err error) {
	o.access.Lock()
	if !o.closed {
		o.closed = true
		o.err = err
	}
	o.access.Unlock()
	o.signal()
}

func (o *Outbox) Abort(err error) {
	o.access.Lock()
	o.closed, o.err = true, err
	waiters := o.waiters
	o.messages, o.waiters = nil, nil
	o.pendingMotion = false
	o.access.Unlock()
	for _, waiter := range waiters {
		waiter <- err
	}
	o.signal()
}

func (o *Outbox) signal() {
	select {
	case o.wake <- struct{}{}:
	default:
	}
}

func (o *Outbox) take(spareMessages [][]byte, spareWaiters []chan error) ([][]byte, []chan error, bool) {
	o.access.Lock()
	defer o.access.Unlock()
	messages, waiters := o.messages, o.waiters
	o.messages, o.waiters = spareMessages, spareWaiters
	o.pendingMotion = false
	return messages, waiters, o.closed
}

type Writer struct {
	conn    net.Conn
	encode  func(wire []byte, messages [][]byte) []byte
	wire    []byte
	written atomic.Uint64
}

func NewWriter(conn net.Conn) *Writer {
	return &Writer{conn: conn}
}

func (w *Writer) SetEncoder(encode func(wire []byte, messages [][]byte) []byte) {
	w.encode = encode
}

func (w *Writer) Written() uint64 {
	return w.written.Load()
}

func (w *Writer) send(data []byte) error {
	for len(data) > 0 {
		piece := data[:min(len(data), writeChunk)]
		written, err := w.conn.Write(piece)
		w.written.Add(uint64(written))
		data = data[written:]
		if err != nil {
			return err
		}
		if written == 0 {
			return io.ErrNoProgress
		}
	}
	return nil
}

func (w *Writer) Write(messages [][]byte) error {
	w.wire = w.wire[:0]
	if w.encode != nil {
		w.wire = w.encode(w.wire, messages)
	} else if len(messages) == 1 {
		return w.send(messages[0])
	} else {
		total := 0
		for _, message := range messages {
			total += len(message)
		}
		w.wire = slices.Grow(w.wire, total)
		for _, message := range messages {
			w.wire = append(w.wire, message...)
		}
	}
	err := w.send(w.wire)
	if cap(w.wire) > maxRetainedWire {
		w.wire = nil
	}
	return err
}

func (w *Writer) Run(ctx context.Context, box *Outbox) error {
	stop := context.AfterFunc(ctx, func() {
		box.Abort(context.Cause(ctx))
		w.conn.Close()
	})
	defer stop()
	var messages [][]byte
	var waiters []chan error
	for range box.wake {
		var closed bool
		messages, waiters, closed = box.take(messages[:0], waiters[:0])
		var err error
		if ctx.Err() == nil && len(messages) > 0 {
			err = w.Write(messages)
		}
		cause := context.Cause(ctx)
		if cause != nil {
			err = cause
		}
		for _, waiter := range waiters {
			waiter <- err
		}
		if err != nil {
			box.Abort(err)
			if cause != nil {
				return nil
			}
			return err
		}
		if closed {
			return nil
		}
		clear(messages)
		clear(waiters)
		if cap(messages) > maxRetainedMessages {
			messages = nil
		}
		if cap(waiters) > maxRetainedMessages {
			waiters = nil
		}
	}
	return nil
}
