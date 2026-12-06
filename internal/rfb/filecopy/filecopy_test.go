package filecopy

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io/fs"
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

func TestUpload256KiBZeroCorruptionAndDownloadRoundTrip(t *testing.T) {
	if chunkSize != 256<<10 {
		t.Fatalf("expected chunkSize = 256 KiB, got %d", chunkSize)
	}

	// 2 full 256 KiB chunks + 190 KiB tail = 702 KiB deterministic pattern.
	payloadSize := 2*(256<<10) + 190<<10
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
	wantChunks := []int{256 << 10, 256 << 10, 190 << 10}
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
