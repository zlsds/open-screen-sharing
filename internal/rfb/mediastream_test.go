package rfb

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

func reserveLoopbackUDPPort(t *testing.T) uint16 {
	t.Helper()
	conn, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := uint16(conn.LocalAddr().(*net.UDPAddr).Port)
	_ = conn.Close()
	return port
}

func encodeMediaPorts(videoPort, audioPort uint16, audioEnabled, hdr bool) []byte {
	body := make([]byte, 26)
	binary.BigEndian.PutUint16(body[0:], 1)
	binary.BigEndian.PutUint16(body[8:], audioPort)
	if audioEnabled {
		binary.BigEndian.PutUint32(body[10:], 1)
	}
	binary.BigEndian.PutUint16(body[14:], videoPort)
	videoFlags := uint32(1)
	if hdr {
		videoFlags |= 2
	}
	binary.BigEndian.PutUint32(body[16:], videoFlags)
	payload := make([]byte, 2+len(body))
	binary.BigEndian.PutUint16(payload[0:], uint16(len(body)))
	copy(payload[2:], body)
	return payload
}

func encodeMediaAnswer() []byte {
	body := make([]byte, 18)
	binary.BigEndian.PutUint16(body[0:], 2)
	payload := make([]byte, 2+len(body))
	binary.BigEndian.PutUint16(payload[0:], uint16(len(body)))
	copy(payload[2:], body)
	return payload
}

func encodeMediaTruncatedAnswer() []byte {
	body := make([]byte, 10)
	binary.BigEndian.PutUint16(body[0:], 2)
	payload := make([]byte, 2+len(body))
	binary.BigEndian.PutUint16(payload[0:], uint16(len(body)))
	copy(payload[2:], body)
	return payload
}

func encodeMediaServerError(errType, subCode uint32) []byte {
	body := make([]byte, 16)
	binary.BigEndian.PutUint16(body[0:], 3)
	binary.BigEndian.PutUint32(body[8:], errType)
	binary.BigEndian.PutUint32(body[12:], subCode)
	payload := make([]byte, 2+len(body))
	binary.BigEndian.PutUint16(payload[0:], uint16(len(body)))
	copy(payload[2:], body)
	return payload
}

type recordingMediaSink struct {
	stoppedMu sync.Mutex
	stopped   []error
	calls     atomic.Int32
}

func (s *recordingMediaSink) VideoFormat(media.VideoFormat)         {}
func (s *recordingMediaSink) VideoAccessUnit(media.VideoAccessUnit) {}
func (s *recordingMediaSink) AudioFormat(media.AudioFormat)         {}
func (s *recordingMediaSink) AudioPacket(media.AudioPacket)         {}
func (s *recordingMediaSink) StreamStopped(err error) {
	s.calls.Add(1)
	s.stoppedMu.Lock()
	s.stopped = append(s.stopped, err)
	s.stoppedMu.Unlock()
}

func newLoopbackMediaClient(t *testing.T, sink media.Sink) (*Client, *bytes.Buffer, *sync.Mutex) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	serverCh := make(chan net.Conn, 1)
	go func() {
		conn, err := ln.Accept()
		if err == nil {
			serverCh <- conn
		}
	}()

	clientConn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	serverConn := <-serverCh

	var sentMu sync.Mutex
	var sentBuf bytes.Buffer
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		defer serverConn.Close()
		var tmp [4096]byte
		for {
			n, err := serverConn.Read(tmp[:])
			if n > 0 {
				sentMu.Lock()
				sentBuf.Write(tmp[:n])
				sentMu.Unlock()
			}
			if err != nil {
				return
			}
		}
	}()

	ctx, cancel := context.WithCancelCause(context.Background())
	box := outbox.New()
	writer := outbox.NewWriter(clientConn)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	client := &Client{
		logger:     slog.New(slog.DiscardHandler),
		conn:       clientConn,
		outbox:     box,
		writer:     writer,
		writerDone: writerDone,
		ctx:        ctx,
		cancel:     cancel,
		running:    true,
	}
	client.info.Extended = true
	client.info.Commands[media.ClientMessageMediaStream/8] |= 0x80 >> (media.ClientMessageMediaStream % 8)

	t.Cleanup(func() {
		_ = client.StopMediaStream()
		cancel(io.EOF)
		box.Abort(io.EOF)
		_ = clientConn.Close()
		_ = serverConn.Close()
		<-writerDone
		<-readerDone
	})

	if err := client.StartMediaStream(media.OfferOptions{
		Codecs:        []media.Codec{media.CodecHEVC},
		TilesPerFrame: 1,
		Audio:         true,
	}, sink); err != nil {
		t.Fatalf("StartMediaStream: %v", err)
	}
	return client, &sentBuf, &sentMu
}

func feedMediaMessage(t *testing.T, client *Client, payload []byte) {
	t.Helper()
	client.stream = newStream(readerConn{Reader: bytes.NewReader(payload)})
	if err := client.receiveMediaStream(); err != nil {
		t.Fatalf("receiveMediaStream: %v", err)
	}
}

func countSentOffers(buf *bytes.Buffer, mu *sync.Mutex, offerMsg []byte) int {
	mu.Lock()
	defer mu.Unlock()
	return bytes.Count(buf.Bytes(), offerMsg)
}

func waitForSentOffers(t *testing.T, buf *bytes.Buffer, mu *sync.Mutex, offerMsg []byte, want int) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if countSentOffers(buf, mu, offerMsg) >= want {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("sent offers = %d, want at least %d", countSentOffers(buf, mu, offerMsg), want)
}

func TestReceiveMediaStreamReofferOnMovedPorts(t *testing.T) {
	t.Run("skips second Ports while unanswered and recreates stream on Answer", func(t *testing.T) {
		sink := &recordingMediaSink{}
		client, sentBuf, sentMu := newLoopbackMediaClient(t, sink)

		videoA := reserveLoopbackUDPPort(t)
		audioA := reserveLoopbackUDPPort(t)
		videoB := reserveLoopbackUDPPort(t)
		audioB := reserveLoopbackUDPPort(t)

		// 1. Initial Ports A arrives -> binds Ports A and sends Offer #1.
		feedMediaMessage(t, client, encodeMediaPorts(videoA, audioA, true, false))
		client.access.Lock()
		session1 := client.media
		offerToken := append([]byte(nil), session1.offer.Message()[20:36]...)
		unanswered1 := session1.unanswered
		client.access.Unlock()
		if !unanswered1 {
			t.Fatal("expected session.unanswered=true after initial Ports")
		}
		if got := session1.stream.Stats().Ports.Video.Port; got != videoA {
			t.Fatalf("initial bound video port = %d, want %d", got, videoA)
		}
		waitForSentOffers(t, sentBuf, sentMu, offerToken, 1)

		// 2. Second Ports B with moved ports arrives while Offer #1 is unanswered.
		// Must skip HandleRectangle (must NOT kill stream with 'server moved the media ports').
		feedMediaMessage(t, client, encodeMediaPorts(videoB, audioB, true, false))
		client.access.Lock()
		stillSameSession := client.media == session1
		reofferSet := session1.reoffer
		client.access.Unlock()
		if !stillSameSession {
			t.Fatal("session was unexpectedly replaced or cleared on unanswered second Ports")
		}
		if !reofferSet {
			t.Fatal("expected session.reoffer=true after moved Ports while unanswered")
		}
		if got := sink.calls.Load(); got != 0 {
			t.Fatalf("StreamStopped called %d times after unanswered moved Ports, want 0", got)
		}

		// 3. Stale Answer arrives -> reoffer fires, recreates fresh media.Stream bound to Ports B, sends Offer #2.
		feedMediaMessage(t, client, encodeMediaAnswer())
		client.access.Lock()
		session2 := client.media
		unanswered2 := session2 != nil && session2.unanswered
		client.access.Unlock()
		if session2 == nil || session2 == session1 {
			t.Fatal("expected fresh mediaSession/media.Stream on moved-port reoffer")
		}
		if !unanswered2 {
			t.Fatal("expected replacement session.unanswered=true after reoffer")
		}
		if got := session2.stream.Stats().Ports.Video.Port; got != videoB {
			t.Fatalf("replacement bound video port = %d, want %d", got, videoB)
		}
		if got := session2.stream.Stats().Ports.Audio.Port; got != audioB {
			t.Fatalf("replacement bound audio port = %d, want %d", got, audioB)
		}
		offerToken2 := append([]byte(nil), session2.offer.Message()[20:36]...)
		if bytes.Equal(offerToken2, offerToken) {
			t.Fatal("expected replacement offer on moved ports to use a fresh session token/keys/SSRC")
		}
		waitForSentOffers(t, sentBuf, sentMu, offerToken2, 1)
		if got := sink.calls.Load(); got != 0 {
			t.Fatalf("StreamStopped called %d times during seamless port-change reoffer, want 0", got)
		}

		// 4. Answer #2 clears unanswered cleanly.
		feedMediaMessage(t, client, encodeMediaAnswer())
		client.access.Lock()
		unansweredFinal := client.media.unanswered
		client.access.Unlock()
		if unansweredFinal {
			t.Fatal("expected unanswered=false after second Answer")
		}
	})

	t.Run("reoffer is not dropped when ServerError arrives for stale offer", func(t *testing.T) {
		sink := &recordingMediaSink{}
		client, sentBuf, sentMu := newLoopbackMediaClient(t, sink)

		videoA := reserveLoopbackUDPPort(t)
		audioA := reserveLoopbackUDPPort(t)
		videoB := reserveLoopbackUDPPort(t)
		audioB := reserveLoopbackUDPPort(t)

		feedMediaMessage(t, client, encodeMediaPorts(videoA, audioA, true, false))
		client.access.Lock()
		session1 := client.media
		offerToken := append([]byte(nil), session1.offer.Message()[20:36]...)
		client.access.Unlock()
		waitForSentOffers(t, sentBuf, sentMu, offerToken, 1)

		// Second Ports B while Offer #1 is unanswered.
		feedMediaMessage(t, client, encodeMediaPorts(videoB, audioB, true, false))

		// Server rejects stale Offer #1 with ServerError (type 3).
		// Must NOT drop reoffer or stop the stream!
		feedMediaMessage(t, client, encodeMediaServerError(2, 3))

		client.access.Lock()
		session2 := client.media
		unanswered2 := session2 != nil && session2.unanswered
		client.access.Unlock()
		if session2 == nil || session2 == session1 {
			t.Fatal("expected fresh mediaSession/media.Stream after ServerError triggered reoffer")
		}
		if !unanswered2 {
			t.Fatal("expected replacement session.unanswered=true after ServerError reoffer")
		}
		if got := session2.stream.Stats().Ports.Video.Port; got != videoB {
			t.Fatalf("replacement bound video port = %d, want %d", got, videoB)
		}
		offerToken2 := append([]byte(nil), session2.offer.Message()[20:36]...)
		if bytes.Equal(offerToken2, offerToken) {
			t.Fatal("expected replacement offer after ServerError on moved ports to use a fresh session token/keys/SSRC")
		}
		waitForSentOffers(t, sentBuf, sentMu, offerToken2, 1)
		time.Sleep(30 * time.Millisecond)
		if got := sink.calls.Load(); got != 0 {
			t.Fatalf("StreamStopped called %d times on superseded ServerError, want 0", got)
		}
	})
}

func TestReceiveMediaStreamAnswerRunsHandleRectangleBeforeReleaseDisplayChanges(t *testing.T) {
	t.Run("valid Answer releases held display changes after HandleRectangle", func(t *testing.T) {
		sink := &recordingMediaSink{}
		client, sentBuf, sentMu := newLoopbackMediaClient(t, sink)

		videoPort := reserveLoopbackUDPPort(t)
		audioPort := reserveLoopbackUDPPort(t)
		feedMediaMessage(t, client, encodeMediaPorts(videoPort, audioPort, true, false))

		marker := []byte{0xde, 0xad, 0xbe, 0xef}
		client.access.Lock()
		client.heldDisplay = []heldDisplayChange{{message: marker}}
		client.access.Unlock()

		feedMediaMessage(t, client, encodeMediaAnswer())

		client.access.Lock()
		heldLen := len(client.heldDisplay)
		reconfiguring := client.media != nil && client.media.reconfiguring
		client.access.Unlock()
		if heldLen != 0 {
			t.Fatalf("heldDisplay len = %d, want 0 after valid Answer", heldLen)
		}
		if !reconfiguring {
			t.Fatal("expected media.reconfiguring=true after releaseDisplayChangesLocked")
		}
		deadline := time.Now().Add(time.Second)
		for time.Now().Before(deadline) {
			sentMu.Lock()
			found := bytes.Contains(sentBuf.Bytes(), marker)
			sentMu.Unlock()
			if found {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatal("expected held display change message to be flushed after valid Answer")
	})

	t.Run("malformed Answer fails HandleRectangle before releasing held display changes", func(t *testing.T) {
		stoppedCh := make(chan error, 1)
		sink := &blockingMediaSink{
			onStopped: func(err error) {
				stoppedCh <- err
			},
		}
		client, sentBuf, sentMu := newLoopbackMediaClient(t, sink)

		videoPort := reserveLoopbackUDPPort(t)
		audioPort := reserveLoopbackUDPPort(t)
		feedMediaMessage(t, client, encodeMediaPorts(videoPort, audioPort, true, false))

		// Lock mediaLifecycle briefly so endMediaSession cannot immediately flush heldDisplay
		// before we inspect that receiveMediaStream itself did NOT release display changes.
		marker := []byte{0xca, 0xfe, 0xba, 0xbe}
		client.access.Lock()
		client.heldDisplay = []heldDisplayChange{{message: marker}}
		client.access.Unlock()

		client.mediaLifecycle.Lock()
		feedMediaMessage(t, client, encodeMediaTruncatedAnswer())

		client.access.Lock()
		heldLen := len(client.heldDisplay)
		unanswered := client.media != nil && client.media.unanswered
		client.access.Unlock()
		sentMu.Lock()
		flushedMarker := bytes.Contains(sentBuf.Bytes(), marker)
		sentMu.Unlock()
		client.mediaLifecycle.Unlock()

		if heldLen != 1 || flushedMarker {
			t.Fatalf("malformed Answer prematurely released held display changes (heldLen=%d flushed=%v)", heldLen, flushedMarker)
		}
		if unanswered {
			t.Fatal("expected session.unanswered=false after malformed Answer")
		}
		select {
		case err := <-stoppedCh:
			if err == nil {
				t.Fatal("expected non-nil error in StreamStopped for malformed Answer")
			}
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for StreamStopped after malformed Answer")
		}
	})
}
