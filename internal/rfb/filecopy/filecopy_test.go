package filecopy

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"testing/fstest"
	"time"
)

type recordingConn struct {
	mu          sync.Mutex
	messages    [][]byte
	onSend      func([]byte)
	downloading []bool
}

func (c *recordingConn) SendMessage(message []byte) error {
	cloned := bytes.Clone(message)
	c.mu.Lock()
	c.messages = append(c.messages, cloned)
	cb := c.onSend
	c.mu.Unlock()
	if cb != nil {
		cb(cloned)
	}
	return nil
}

func (c *recordingConn) SetDownloading(active bool) error {
	c.mu.Lock()
	c.downloading = append(c.downloading, active)
	c.mu.Unlock()
	return nil
}

func (c *recordingConn) count() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.messages)
}

type blockingFS struct {
	base    fs.FS
	entered chan struct{}
	once    sync.Once
	release chan struct{}
}

func (b *blockingFS) Open(name string) (fs.File, error) {
	b.once.Do(func() { close(b.entered) })
	<-b.release
	return b.base.Open(name)
}

func (b *blockingFS) Stat(name string) (fs.FileInfo, error) {
	b.once.Do(func() { close(b.entered) })
	<-b.release
	return fs.Stat(b.base, name)
}

func (b *blockingFS) ReadDir(name string) ([]fs.DirEntry, error) {
	b.once.Do(func() { close(b.entered) })
	<-b.release
	return fs.ReadDir(b.base, name)
}

func receiverDoneWire(session uint32, status int16, name string) []byte {
	bodySize := 4 + len(name)
	msg := appendHeader(make([]byte, 0, headerSize+bodySize), commandReceiverDone, session, bodySize)
	msg = binary.BigEndian.AppendUint16(msg, uint16(status))
	msg = binary.BigEndian.AppendUint16(msg, uint16(len(name)))
	return append(msg, name...)
}

func TestUploadPlansAsynchronouslyAndCancelsCleanly(t *testing.T) {
	base := fstest.MapFS{
		"bigdir":          {Mode: fs.ModeDir | 0o755},
		"bigdir/file.bin": {Data: []byte("hello"), Mode: 0o644},
	}
	bfs := &blockingFS{
		base:    base,
		entered: make(chan struct{}),
		release: make(chan struct{}),
	}
	conn := &recordingConn{}
	manager := NewManager(conn, Capabilities{FileCopy: true})

	start := time.Now()
	transfer, err := manager.Upload(context.Background(), Source{fsys: bfs, name: "bigdir"}, "~/Desktop", nil)
	if err != nil {
		t.Fatalf("Upload returned error: %v", err)
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("Upload blocked for %v while filesystem walk was gated", elapsed)
	}

	// Wait until the background goroutine actually enters planning, then cancel before releasing.
	select {
	case <-bfs.entered:
	case <-time.After(time.Second):
		t.Fatal("background upload planning never started")
	}

	if err := transfer.Cancel(); err != nil {
		t.Fatalf("Cancel failed: %v", err)
	}
	close(bfs.release)

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_, err = transfer.Wait(ctx)
	if !errors.Is(err, ErrCanceled) {
		t.Fatalf("expected ErrCanceled after canceling during planning, got %v", err)
	}
	if conn.count() != 0 {
		t.Fatalf("expected 0 wire messages when canceled during planning, got %d", conn.count())
	}
}

func TestUpload64KiBZeroCorruptionAndDownloadRoundTrip(t *testing.T) {
	if chunkSize != 64<<10 {
		t.Fatalf("expected chunkSize = 64 KiB, got %d", chunkSize)
	}

	// 10 full 64 KiB chunks + 62 KiB tail = 702 KiB deterministic pattern.
	payloadSize := 10*(64<<10) + 62<<10
	payload := make([]byte, payloadSize)
	for i := range payload {
		payload[i] = byte((i*31 + i/257 + 7) & 0xff)
	}

	fsys := fstest.MapFS{
		"payload.bin": {Data: payload, Mode: 0o644},
	}

	var (
		manager     *Manager
		rebuilt     bytes.Buffer
		chunkSizes  []int
		mu          sync.Mutex
		sawTotal    int64
		lastProg    Progress
		progMu      sync.Mutex
	)
	conn := &recordingConn{
		onSend: func(msg []byte) {
			if len(msg) < headerSize || msg[0] != MessageType {
				t.Errorf("invalid wire frame header len=%d", len(msg))
				return
			}
			cmd := binary.BigEndian.Uint16(msg[8:10])
			session := binary.BigEndian.Uint32(msg[10:14])
			body := msg[headerSize:]
			switch cmd {
			case commandData:
				data, err := parseData(body)
				if err != nil {
					t.Errorf("parseData failed: %v", err)
					return
				}
				mu.Lock()
				chunkSizes = append(chunkSizes, len(data))
				rebuilt.Write(data)
				mu.Unlock()
			case commandEnd:
				wire := receiverDoneWire(session, 0, "payload.bin")
				go func() {
					_ = manager.ReadMessage(bytes.NewReader(wire[1:]))
				}()
			}
		},
	}
	manager = NewManager(conn, Capabilities{FileCopy: true})

	transfer, err := manager.Upload(context.Background(), Source{fsys: fsys, name: "payload.bin"}, "~/Desktop", func(p Progress) {
		progMu.Lock()
		if p.Total > 0 {
			sawTotal = p.Total
		}
		lastProg = p
		progMu.Unlock()
	})
	if err != nil {
		t.Fatalf("Upload failed: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	res, err := transfer.Wait(ctx)
	if err != nil {
		t.Fatalf("Upload Wait failed: %v", err)
	}
	if res.Name != "payload.bin" {
		t.Fatalf("unexpected upload result name %q", res.Name)
	}

	mu.Lock()
	gotBytes := rebuilt.Bytes()
	gotChunks := append([]int(nil), chunkSizes...)
	mu.Unlock()

	if !bytes.Equal(gotBytes, payload) {
		t.Fatalf("uploaded payload corrupted: got %d bytes, want %d bytes", len(gotBytes), len(payload))
	}
	wantChunks := []int{
		64 << 10, 64 << 10, 64 << 10, 64 << 10, 64 << 10,
		64 << 10, 64 << 10, 64 << 10, 64 << 10, 64 << 10,
		62 << 10,
	}
	if len(gotChunks) != len(wantChunks) {
		t.Fatalf("unexpected chunk count: got %v, want %v", gotChunks, wantChunks)
	}
	for i := range wantChunks {
		if gotChunks[i] != wantChunks[i] {
			t.Fatalf("chunk %d size = %d, want %d", i, gotChunks[i], wantChunks[i])
		}
	}

	progMu.Lock()
	if sawTotal != int64(payloadSize) {
		t.Fatalf("expected progress Total=%d after async plan, got %d", payloadSize, sawTotal)
	}
	if lastProg.Transferred != int64(payloadSize) {
		t.Fatalf("expected final flushed Transferred=%d, got %d", payloadSize, lastProg.Transferred)
	}
	progMu.Unlock()

	// Round-trip Download through Manager.ReadMessage to exercise pooled packet buffers under -race.
	downloadDir := t.TempDir()
	var dlManager *Manager
	dlConn := &recordingConn{
		onSend: func(msg []byte) {
			cmd := binary.BigEndian.Uint16(msg[8:10])
			session := binary.BigEndian.Uint32(msg[10:14])
			if cmd != commandStartSend {
				return
			}
			go func() {
				var stream bytes.Buffer
				writeFrame := func(frame []byte) {
					// ReadMessage expects MessageType byte already consumed by RFB dispatcher.
					stream.Write(frame[1:])
				}
				writeFrame(itemInfoMessage(session, totals{singleFile: true, logical: uint64(payloadSize), files: 1}))
				itemMsg, err := newItemMessage(session, &wireItem{
					itemType: itemTypeFile,
					mode:     posixMode(0o644, itemTypeFile),
					dataSize: uint64(payloadSize),
					name:     "payload.bin",
				})
				if err != nil {
					t.Errorf("newItemMessage failed: %v", err)
					return
				}
				writeFrame(itemMsg)
				for off := 0; off < len(payload); off += chunkSize {
					end := min(off+chunkSize, len(payload))
					writeFrame(dataMessage(session, payload[off:end]))
				}
				writeFrame(endMessage(session, 0))
				for stream.Len() > 0 {
					if err := dlManager.ReadMessage(&stream); err != nil {
						t.Errorf("ReadMessage failed: %v", err)
						return
					}
				}
			}()
		},
	}
	dlManager = NewManager(dlConn, Capabilities{FileCopy: true})
	dlTransfer, err := dlManager.Download(context.Background(), "/Users/test/payload.bin", downloadDir, nil)
	if err != nil {
		t.Fatalf("Download failed: %v", err)
	}
	dlRes, err := dlTransfer.Wait(ctx)
	if err != nil {
		t.Fatalf("Download Wait failed: %v", err)
	}
	if dlRes.Name != "payload.bin" {
		t.Fatalf("unexpected download name %q", dlRes.Name)
	}
	diskData, err := os.ReadFile(filepath.Join(downloadDir, "payload.bin"))
	if err != nil {
		t.Fatalf("read downloaded file failed: %v", err)
	}
	if !bytes.Equal(diskData, payload) {
		t.Fatalf("downloaded file mismatch: got %d bytes, want %d bytes", len(diskData), len(payload))
	}
}

func TestProgressThrottling10HzAndImmediateStateFlush(t *testing.T) {
	conn := &recordingConn{}
	manager := NewManager(conn, Capabilities{FileCopy: true})

	var (
		mu      sync.Mutex
		updates []Progress
		flushed = make(chan Progress, 64)
	)
	transfer := newTransfer(manager, ToMac, func(p Progress) {
		mu.Lock()
		updates = append(updates, p)
		mu.Unlock()
		select {
		case flushed <- p:
		default:
		}
	})
	if err := manager.register(transfer); err != nil {
		t.Fatal(err)
	}
	go transfer.notifyProgress()

	// 1. Initial Total update flushes immediately.
	transfer.update(func(p *Progress) {
		p.Total = 100 << 20
		p.Item = "a.bin"
	})
	select {
	case p := <-flushed:
		if p.Total != 100<<20 || p.Item != "a.bin" {
			t.Fatalf("unexpected initial progress %+v", p)
		}
	case <-time.After(100 * time.Millisecond):
		t.Fatal("initial metadata update did not flush immediately")
	}

	// 2. 200 pure byte updates over ~250ms should be throttled to <= 4 callbacks (<= 10 Hz).
	mu.Lock()
	beforeCount := len(updates)
	mu.Unlock()

	for i := 1; i <= 200; i++ {
		transfer.update(func(p *Progress) {
			p.Transferred = int64(i * 1024)
		})
		time.Sleep(1250 * time.Microsecond)
	}
	// Drain channel snapshot.
	mu.Lock()
	byteCallbacks := len(updates) - beforeCount
	mu.Unlock()
	if byteCallbacks > 5 {
		t.Fatalf("expected <= 5 callbacks for ~250ms of pure byte updates (<= 10 Hz), got %d", byteCallbacks)
	}
	if byteCallbacks < 1 {
		t.Fatalf("expected at least 1 throttled byte callback in ~250ms, got %d", byteCallbacks)
	}

	// Drain buffered channel before testing immediate state transitions.
	for len(flushed) > 0 {
		<-flushed
	}

	// 3. Emit a byte update, then immediately change Item -> must flush immediately (< 50ms).
	transfer.update(func(p *Progress) {
		p.Transferred += 1024
	})
	start := time.Now()
	transfer.update(func(p *Progress) {
		p.Item = "b.bin"
	})
	select {
	case p := <-flushed:
		if p.Item != "b.bin" {
			t.Fatalf("expected item b.bin, got %+v", p)
		}
		if elapsed := time.Since(start); elapsed > 50*time.Millisecond {
			t.Fatalf("item transition took %v instead of flushing immediately", elapsed)
		}
	case <-time.After(80 * time.Millisecond):
		t.Fatal("item transition did not flush immediately")
	}

	// 4. Pause & Resume transitions must flush immediately (< 50ms).
	start = time.Now()
	if err := transfer.Pause(); err != nil {
		t.Fatal(err)
	}
	select {
	case p := <-flushed:
		if !p.Paused {
			t.Fatalf("expected Paused=true, got %+v", p)
		}
		if elapsed := time.Since(start); elapsed > 50*time.Millisecond {
			t.Fatalf("Pause took %v instead of flushing immediately", elapsed)
		}
	case <-time.After(80 * time.Millisecond):
		t.Fatal("Pause transition did not flush immediately")
	}

	start = time.Now()
	if err := transfer.Resume(); err != nil {
		t.Fatal(err)
	}
	select {
	case p := <-flushed:
		if p.Paused {
			t.Fatalf("expected Paused=false, got %+v", p)
		}
		if elapsed := time.Since(start); elapsed > 50*time.Millisecond {
			t.Fatalf("Resume took %v instead of flushing immediately", elapsed)
		}
	case <-time.After(80 * time.Millisecond):
		t.Fatal("Resume transition did not flush immediately")
	}

	// 5. Final byte update immediately followed by finish() MUST flush final Transferred before finish returns.
	transfer.update(func(p *Progress) {
		p.Transferred = 100 << 20
	})
	transfer.finish(Result{Name: "b.bin"}, nil)

	mu.Lock()
	final := updates[len(updates)-1]
	mu.Unlock()
	if final.Transferred != 100<<20 {
		t.Fatalf("expected finish() to flush final Transferred=%d, got %d", 100<<20, final.Transferred)
	}
}

func TestDownloadNonBlockingQueueOverflowAndCancel(t *testing.T) {
	origCap := maximumQueuedDownloadBytes
	maximumQueuedDownloadBytes = 256
	t.Cleanup(func() { maximumQueuedDownloadBytes = origCap })

	started := make(chan struct{})
	var startOnce sync.Once
	conn := &recordingConn{
		onSend: func(msg []byte) {
			if len(msg) >= headerSize && binary.BigEndian.Uint16(msg[8:10]) == commandStartSend {
				startOnce.Do(func() { close(started) })
			}
		},
	}
	manager := NewManager(conn, Capabilities{FileCopy: true})
	transfer, err := manager.Download(context.Background(), "/Users/test/big.bin", t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("download never sent startSend")
	}

	dl := transfer.handler.(*download)
	// Hold queueMu briefly? No: send messages faster than cap via ReadMessage so handle() overflows immediately.
	// Even better: fill queue via direct handle() calls exceeding 256 bytes; handle() MUST never block!
	done := make(chan struct{})
	go func() {
		defer close(done)
		// Lock download consumer by injecting huge burst > 256 bytes in one call.
		big := make([]byte, 512)
		dl.handle(commandData, big, nil)
	}()
	select {
	case <-done:
	case <-time.After(200 * time.Millisecond):
		t.Fatal("download.handle() blocked on queue overflow")
	}

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err := transfer.Wait(ctx); err == nil {
		t.Fatal("expected download transfer to fail on queue overflow")
	}
}

func TestDownloadQueueAccountsPooledBufferCapAndZeroLengthCap(t *testing.T) {
	t.Run("small pooled buffers charge backing capacity", func(t *testing.T) {
		origCap := maximumQueuedDownloadBytes
		maximumQueuedDownloadBytes = 256 << 10 // 256 KiB -> at most 3 full 64 KiB pooled buffers
		t.Cleanup(func() { maximumQueuedDownloadBytes = origCap })

		transfer := newTransfer(nil, FromMac, nil)
		dl := &download{
			transfer:         transfer,
			maxQueueBytes:    maximumQueuedDownloadBytes,
			maxQueueMessages: maximumQueuedDownloadMessages,
		}
		dl.queueCond = sync.NewCond(&dl.queueMu)
		transfer.handler = dl

		for range 8 {
			pb := getPacketBuffer(1) // 1-byte payload backed by >=64 KiB pooled slice
			dl.handle(commandData, pb.data, pb)
			if transfer.stopped() {
				break
			}
		}
		if !dl.queueOverflow || !transfer.stopped() {
			t.Fatalf("expected pooled 1-byte messages to hit 256 KiB cap (queuedBytes=%d, len=%d)", dl.queuedBytes, len(dl.queue))
		}
		dl.drainMessages()
	})

	t.Run("zero-length records hit message count cap", func(t *testing.T) {
		transfer := newTransfer(nil, FromMac, nil)
		dl := &download{
			transfer:         transfer,
			maxQueueBytes:    32 << 20, // huge byte cap so message count cap triggers first
			maxQueueMessages: maximumQueuedDownloadMessages,
		}
		dl.queueCond = sync.NewCond(&dl.queueMu)
		transfer.handler = dl

		for i := range maximumQueuedDownloadMessages + 5 {
			dl.handle(commandData, nil, nil)
			if transfer.stopped() {
				if i != maximumQueuedDownloadMessages {
					t.Fatalf("overflowed at message %d, want %d", i, maximumQueuedDownloadMessages)
				}
				break
			}
		}
		if !dl.queueOverflow || !transfer.stopped() {
			t.Fatalf("expected zero-length messages to hit maxQueueMessages=%d (queued=%d, bytes=%d)",
				maximumQueuedDownloadMessages, len(dl.queue)-dl.queueHead, dl.queuedBytes)
		}
		dl.drainMessages()
	})

	t.Run("slow consumer draining within queueWait avoids overflow failure", func(t *testing.T) {
		transfer := newTransfer(nil, FromMac, nil)
		dl := &download{
			transfer:         transfer,
			maxQueueBytes:    32 << 20,
			maxQueueMessages: 2,
			queueWait:        300 * time.Millisecond,
		}
		dl.queueCond = sync.NewCond(&dl.queueMu)
		transfer.handler = dl

		dl.handle(commandData, []byte("a"), nil)
		dl.handle(commandData, []byte("b"), nil)

		go func() {
			time.Sleep(30 * time.Millisecond)
			_, _ = dl.nextMessage()
		}()

		dl.handle(commandData, []byte("c"), nil)
		if dl.queueOverflow || transfer.stopped() {
			t.Fatal("download overflowed despite consumer draining within queueWait")
		}
		dl.drainMessages()
	})
}

func TestDownloadUint64OverflowAndExtendedAttributesBounds(t *testing.T) {
	if got := remainingBytesCapped(math.MaxUint64, 1, maximumUncompressedSize); got != maximumUncompressedSize {
		t.Fatalf("remainingBytesCapped(MaxUint64, 1) = %d, want %d", got, maximumUncompressedSize)
	}
	if got := remainingBytesCapped(100, 200, maximumUncompressedSize); got != 300 {
		t.Fatalf("remainingBytesCapped(100, 200) = %d, want 300", got)
	}

	// d.dataRemaining + d.resourceRemaining wrapping to 0 must still report missing bytes.
	dl := &download{
		itemPath:          "overflow.bin",
		rootName:          "overflow.bin",
		dataRemaining:     math.MaxUint64,
		resourceRemaining: 1,
	}
	if finished, err := dl.process(received{command: commandEnd, body: []byte{0, 0, 0, 0}}); !finished || err == nil {
		t.Fatalf("commandEnd with wrapping uint64 remaining = (%v, %v), want (true, error)", finished, err)
	}
	if err := dl.newItem(nil); err == nil {
		t.Fatal("newItem with wrapping uint64 remaining succeeded, want error")
	}

	// validateExtendedAttributes rejects 0xFFFFFFFF count.
	block := make([]byte, 20)
	copy(block[:4], attributesMagic[:])
	binary.BigEndian.PutUint16(block[8:10], 18)
	binary.BigEndian.PutUint32(block[14:18], 0xFFFFFFFF)
	if err := validateExtendedAttributes(block); err == nil {
		t.Fatal("validateExtendedAttributes(0xFFFFFFFF) succeeded, want error")
	}
}

type failingSendConn struct {
	mu       sync.Mutex
	calls    int
	failFrom int
}

func (c *failingSendConn) SendMessage([]byte) error {
	c.mu.Lock()
	c.calls++
	n := c.calls
	c.mu.Unlock()
	if n >= c.failFrom {
		return io.ErrClosedPipe
	}
	return nil
}

func (c *failingSendConn) SetDownloading(bool) error { return nil }

func TestFailedUploadDoesNotHangQuiesce(t *testing.T) {
	// Fail on 2nd SendMessage (itemInfoMessage, right after start() succeeded).
	conn := &failingSendConn{failFrom: 2}
	manager := NewManager(conn, Capabilities{FileCopy: true})
	fsys := fstest.MapFS{
		"hello.txt": {Data: []byte("hello"), Mode: 0o644},
	}
	transfer, err := manager.Upload(context.Background(), Source{fsys: fsys, name: "hello.txt"}, "~/Desktop", nil)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err := transfer.Wait(ctx); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("Upload Wait err = %v, want io.ErrClosedPipe", err)
	}

	quiesceCtx, qCancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer qCancel()
	if err := manager.Quiesce(quiesceCtx); err != nil {
		t.Fatalf("Quiesce hung after failed upload: %v", err)
	}
}

func TestTransferPacerUnlimitedFastPathAndCongestionCycle(t *testing.T) {
	now := time.Unix(1000, 0)
	pacer := newTransferPacer(func() time.Time { return now })

	// 1. Idle / uncongested: cap == 0 (unlimited), Wait takes zero-sleep fast path.
	if got := pacer.RateLimit(now); got != 0 {
		t.Fatalf("initial RateLimit = %d, want 0 (unlimited)", got)
	}
	fastStart := time.Now()
	for range 1000 {
		if err := pacer.Wait(context.Background(), chunkSize); err != nil {
			t.Fatalf("unlimited fast-path Wait returned error: %v", err)
		}
	}
	if elapsed := time.Since(fastStart); elapsed > 20*time.Millisecond {
		t.Fatalf("1000 unlimited Wait calls took %v, expected zero-sleep fast path", elapsed)
	}

	// 2. First congestion event immediately engages 2 MiB/s cap.
	pacer.NoteCongestion(now)
	if got := pacer.RateLimit(now); got != 2<<20 {
		t.Fatalf("cap after 1st congestion = %d, want %d (2 MiB/s)", got, 2<<20)
	}

	// 3. Recurrence within 500ms cooldown does NOT halve cap, but refreshes calm timer.
	now = now.Add(200 * time.Millisecond)
	pacer.NoteCongestion(now)
	if got := pacer.RateLimit(now); got != 2<<20 {
		t.Fatalf("cap within 500ms cooldown = %d, want %d (2 MiB/s)", got, 2<<20)
	}

	// 4. Recurrence at >= 500ms after initial engagement halves 2 MiB/s -> 1 MiB/s.
	now = now.Add(300 * time.Millisecond) // t0 + 500ms
	pacer.NoteCongestion(now)
	if got := pacer.RateLimit(now); got != 1<<20 {
		t.Fatalf("cap after 1st halving = %d, want %d (1 MiB/s)", got, 1<<20)
	}

	// 5. Another recurrence after 500ms halves 1 MiB/s -> 512 KiB/s floor.
	now = now.Add(500 * time.Millisecond) // t0 + 1000ms
	pacer.NoteCongestion(now)
	if got := pacer.RateLimit(now); got != 512<<10 {
		t.Fatalf("cap after 2nd halving = %d, want %d (512 KiB/s)", got, 512<<10)
	}

	// 6. Further recurrence after 500ms stays clamped at 512 KiB/s floor.
	now = now.Add(500 * time.Millisecond) // t0 + 1500ms
	pacer.NoteCongestion(now)
	if got := pacer.RateLimit(now); got != 512<<10 {
		t.Fatalf("cap at floor = %d, want %d (512 KiB/s)", got, 512<<10)
	}

	// 7. 2s calm hold: cap must NOT increase at 1.9s or 2.0s after last congestion.
	if got := pacer.RateLimit(now.Add(1900 * time.Millisecond)); got != 512<<10 {
		t.Fatalf("cap at 1.9s calm = %d, want 512 KiB/s", got)
	}
	if got := pacer.RateLimit(now.Add(2 * time.Second)); got != 512<<10 {
		t.Fatalf("cap at exact 2.0s calm boundary = %d, want 512 KiB/s", got)
	}

	// 8. 1.5x/s recovery after the 2s calm hold.
	now = now.Add(3 * time.Second) // 1s of recovery after 2s calm hold -> 512 KiB/s * 1.5 = 768 KiB/s
	if got := pacer.RateLimit(now); got != 768<<10 {
		t.Fatalf("cap after 1s recovery = %d, want %d (768 KiB/s)", got, 768<<10)
	}
	now = now.Add(1 * time.Second) // 2s of recovery -> 768 KiB/s * 1.5 = 1152 KiB/s
	if got := pacer.RateLimit(now); got != 1152<<10 {
		t.Fatalf("cap after 2s recovery = %d, want %d (1152 KiB/s)", got, 1152<<10)
	}

	// 9. Once ramp reaches >= 32 MiB/s (512 KiB/s * 1.5^11 > 32 MiB/s), resets to 0 (unlimited).
	now = now.Add(9 * time.Second) // 11s total recovery
	if got := pacer.RateLimit(now); got != 0 {
		t.Fatalf("cap after reaching >= 32 MiB/s = %d, want 0 (unlimited)", got)
	}
	if pacer.fastCap.Load() != 0 {
		t.Fatalf("fastCap atomic = %d, want 0", pacer.fastCap.Load())
	}
}

func TestTransferPacerWaitPacingAndContextCancel(t *testing.T) {
	pacer := NewTransferPacer()
	t0 := time.Now()
	// Drive cap down to 512 KiB/s floor (2 MiB/s -> 1 MiB/s -> 512 KiB/s).
	pacer.NoteCongestion(t0)
	pacer.NoteCongestion(t0.Add(500 * time.Millisecond))
	pacer.NoteCongestion(t0.Add(1000 * time.Millisecond))
	// Reset lastCongestion/lastRefill to real time.Now() at 512 KiB/s floor.
	now := time.Now()
	pacer.NoteCongestion(now)
	if got := pacer.CurrentRateLimit(); got != 512<<10 {
		t.Fatalf("expected 512 KiB/s cap, got %d", got)
	}

	// 1. Pacing 64 KiB at 512 KiB/s should wait ~125ms (check >= 80ms to avoid timer flake).
	start := time.Now()
	if err := pacer.Wait(context.Background(), 64<<10); err != nil {
		t.Fatalf("Wait(64KiB) failed: %v", err)
	}
	if elapsed := time.Since(start); elapsed < 80*time.Millisecond {
		t.Fatalf("Wait(64KiB) at 512 KiB/s returned too quickly: %v", elapsed)
	}

	// 2. Context cancellation interrupts a long Wait immediately.
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Millisecond)
	defer cancel()
	cancelStart := time.Now()
	err := pacer.Wait(ctx, 512<<10) // would take ~1s without cancellation
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected context.DeadlineExceeded, got %v", err)
	}
	if elapsed := time.Since(cancelStart); elapsed > 200*time.Millisecond {
		t.Fatalf("Wait cancellation took too long: %v", elapsed)
	}
}

func TestUploadYieldsToMediaCongestionAndCancelsCleanly(t *testing.T) {
	// 512 KiB upload under 2 MiB/s congestion cap: takes ~250ms and cancels cleanly mid-pace.
	payload := bytes.Repeat([]byte("A"), 512<<10)
	fsys := fstest.MapFS{
		"video-share.bin": {Data: payload, Mode: 0o644},
	}

	var (
		manager *Manager
		chunks  int
		mu      sync.Mutex
	)
	conn := &recordingConn{
		onSend: func(msg []byte) {
			if len(msg) < headerSize {
				return
			}
			cmd := binary.BigEndian.Uint16(msg[8:10])
			session := binary.BigEndian.Uint32(msg[10:14])
			switch cmd {
			case commandData:
				mu.Lock()
				chunks++
				mu.Unlock()
			case commandEnd:
				wire := receiverDoneWire(session, 0, "video-share.bin")
				go func() {
					_ = manager.ReadMessage(bytes.NewReader(wire[1:]))
				}()
			}
		},
	}
	manager = NewManager(conn, Capabilities{FileCopy: true})

	// Signal media congestion before upload starts -> engages 2 MiB/s cap.
	manager.NoteMediaCongestion()
	if got := manager.Pacer().CurrentRateLimit(); got != 2<<20 {
		t.Fatalf("expected manager pacer cap = 2 MiB/s, got %d", got)
	}

	start := time.Now()
	transfer, err := manager.Upload(context.Background(), Source{fsys: fsys, name: "video-share.bin"}, "~/Desktop", nil)
	if err != nil {
		t.Fatalf("Upload failed: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := transfer.Wait(ctx); err != nil {
		t.Fatalf("Upload Wait failed: %v", err)
	}
	elapsed := time.Since(start)
	// 512 KiB at 2 MiB/s = 250ms (allow generous lower bound 150ms for timer jitter).
	if elapsed < 150*time.Millisecond {
		t.Fatalf("congested 512 KiB upload completed in %v; expected pacing at <= 2 MiB/s", elapsed)
	}
	mu.Lock()
	if chunks != 8 {
		t.Fatalf("expected 8 64KiB chunks, got %d", chunks)
	}
	mu.Unlock()

	// Now verify canceling a congested upload interrupts pacer.Wait promptly.
	bigPayload := bytes.Repeat([]byte("B"), 2<<20)
	bigFS := fstest.MapFS{"big.bin": {Data: bigPayload, Mode: 0o644}}
	cancelTransfer, err := manager.Upload(context.Background(), Source{fsys: bigFS, name: "big.bin"}, "~/Desktop", nil)
	if err != nil {
		t.Fatalf("Upload(big) failed: %v", err)
	}
	time.Sleep(40 * time.Millisecond)
	cancelStart := time.Now()
	if err := cancelTransfer.Cancel(); err != nil {
		t.Fatalf("Cancel failed: %v", err)
	}
	waitCtx, wCancel := context.WithTimeout(context.Background(), time.Second)
	defer wCancel()
	if _, err := cancelTransfer.Wait(waitCtx); !errors.Is(err, ErrCanceled) {
		t.Fatalf("expected ErrCanceled, got %v", err)
	}
	if since := time.Since(cancelStart); since > 300*time.Millisecond {
		t.Fatalf("canceling paced upload took %v", since)
	}
}
