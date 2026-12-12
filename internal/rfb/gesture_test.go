package rfb

import (
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/outbox"
)

type parsedWireEvent struct {
	msgType  uint8
	subtype  uint16
	momentum uint32
	fixedX   int32
	fixedY   int32
	pointX   int32
	pointY   int32
}

func parseRFBWireEvents(t *testing.T, data []byte) []parsedWireEvent {
	t.Helper()
	var events []parsedWireEvent
	for len(data) > 0 {
		msgType := data[0]
		switch msgType {
		case 0x17:
			if len(data) < 8 {
				t.Fatalf("truncated 0x17 message: %d bytes", len(data))
			}
			bodyLen := int(binary.BigEndian.Uint16(data[2:4]))
			total := 4 + bodyLen
			if len(data) < total {
				t.Fatalf("truncated 0x17 payload: have %d, need %d", len(data), total)
			}
			subtype := binary.BigEndian.Uint16(data[6:8])
			var momentum uint32
			var fixedX, fixedY, pointX, pointY int32
			if subtype == eventScrollWheel && total >= 8+38 {
				fixedX = int32(binary.BigEndian.Uint32(data[8+6 : 8+10]))
				fixedY = int32(binary.BigEndian.Uint32(data[8+10 : 8+14]))
				pointX = int32(binary.BigEndian.Uint32(data[8+18 : 8+22]))
				pointY = int32(binary.BigEndian.Uint32(data[8+22 : 8+26]))
				momentum = binary.BigEndian.Uint32(data[8+34 : 8+38])
			}
			events = append(events, parsedWireEvent{
				msgType:  msgType,
				subtype:  subtype,
				momentum: momentum,
				fixedX:   fixedX,
				fixedY:   fixedY,
				pointX:   pointX,
				pointY:   pointY,
			})
			data = data[total:]
		case messageHIDReport:
			if len(data) < hidDigitizerMessageSize {
				t.Fatalf("truncated HID message: %d bytes", len(data))
			}
			events = append(events, parsedWireEvent{msgType: msgType})
			data = data[hidDigitizerMessageSize:]
		default:
			t.Fatalf("unexpected RFB message type %#x", msgType)
		}
	}
	return events
}

func TestStopScrollMomentumNonBlockingAndOrdered(t *testing.T) {
	for _, tc := range []struct {
		name string
		wait time.Duration
	}{
		{name: "immediate", wait: 0},
		{name: "after_ticks", wait: 40 * time.Millisecond},
	} {
		t.Run(tc.name, func(t *testing.T) {
			clientConn, serverConn := net.Pipe()
			defer clientConn.Close()
			defer serverConn.Close()

			ctx, cancel := context.WithCancelCause(context.Background())
			defer cancel(nil)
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
				info:       acceptCommands(messageHIDReport, 0x17),
				mode:       ModeControl,
				scale:      1,
				inputReady: true,
				layout: &DisplayLayout{
					Current:  1,
					Displays: []Display{{ID: 1, Backing: Rectangle{Width: 1000, Height: 1000}}},
				},
			}
			client.size.Store(uint64(1000)<<32 | 1000)

			// Start momentum while serverConn is NOT reading yet (network writer blocked on pipe).
			if err := client.StartScrollMomentum(100, 200, 0, 500); err != nil {
				t.Fatalf("StartScrollMomentum failed: %v", err)
			}
			client.access.Lock()
			momentum := client.gestures.momentum
			client.access.Unlock()
			if momentum == nil {
				t.Fatal("expected active momentum")
			}

			if tc.wait > 0 {
				time.Sleep(tc.wait)
			}

			start := time.Now()
			client.StopScrollMomentum()
			elapsed := time.Since(start)
			if elapsed > 10*time.Millisecond {
				t.Fatalf("StopScrollMomentum blocked for %v, expected non-blocking", elapsed)
			}

			// Immediately send TouchBegan right after StopScrollMomentum.
			if err := client.SendTouches([]Touch{{ID: 1, Phase: TouchBegan, X: 250, Y: 250}}); err != nil {
				t.Fatalf("SendTouches after StopScrollMomentum failed: %v", err)
			}

			// Wait for background momentum goroutine to finish cleanly so any late duplicate would show up.
			select {
			case <-momentum.done:
			case <-time.After(time.Second):
				t.Fatal("runMomentum goroutine did not exit after StopScrollMomentum")
			}

			// Drain all queued bytes by closing outbox cleanly and reading until EOF.
			box.Close(nil)
			readDone := make(chan []byte, 1)
			go func() {
				var all []byte
				buf := make([]byte, 4096)
				for {
					n, err := serverConn.Read(buf)
					if n > 0 {
						all = append(all, buf[:n]...)
					}
					if err != nil {
						readDone <- all
						return
					}
				}
			}()
			<-writerDone
			_ = clientConn.Close()
			wire := <-readDone

			events := parseRFBWireEvents(t, wire)
			if len(events) < 3 {
				t.Fatalf("got %d events (%+v), want at least momentumBegin, momentumEnd, TouchBegan", len(events), events)
			}
			if events[0].msgType != 0x17 || events[0].subtype != eventScrollWheel || events[0].momentum != momentumBegin {
				t.Fatalf("event[0] = %+v, want scrollWheel momentumBegin", events[0])
			}

			endIndex := -1
			touchIndex := -1
			for i, ev := range events {
				if ev.msgType == 0x17 && ev.subtype == eventScrollWheel {
					switch ev.momentum {
					case momentumEnd:
						if endIndex >= 0 {
							t.Fatalf("duplicate momentumEnd at index %d (first at %d): %+v", i, endIndex, events)
						}
						endIndex = i
					case momentumContinue:
						if endIndex >= 0 {
							t.Fatalf("momentumContinue at index %d AFTER momentumEnd at %d: %+v", i, endIndex, events)
						}
					}
				}
				if ev.msgType == messageHIDReport && touchIndex < 0 {
					touchIndex = i
				}
			}
			if endIndex < 0 {
				t.Fatalf("missing momentumEnd in events: %+v", events)
			}
			if touchIndex < 0 {
				t.Fatalf("missing TouchBegan in events: %+v", events)
			}
			if endIndex >= touchIndex {
				t.Fatalf("momentumEnd (%d) must precede TouchBegan (%d): %+v", endIndex, touchIndex, events)
			}
		})
	}
}

func TestScrollMomentumConcurrentRaceSafety(t *testing.T) {
	conn := &writeRecordConn{writes: make(chan []byte, 1024)}
	// Drain writes continuously so writer never stalls.
	stopDrain := make(chan struct{})
	go func() {
		for {
			select {
			case <-conn.writes:
			case <-stopDrain:
				return
			}
		}
	}()
	defer close(stopDrain)

	box := outbox.New()
	writer := outbox.NewWriter(conn)
	ctx, cancel := context.WithCancelCause(context.Background())
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		_ = writer.Run(ctx, box)
	}()

	client := &Client{
		logger:     slog.New(slog.DiscardHandler),
		conn:       conn,
		outbox:     box,
		writer:     writer,
		writerDone: writerDone,
		ctx:        ctx,
		cancel:     cancel,
		info:       acceptCommands(messageHIDReport, 0x17),
		mode:       ModeControl,
		scale:      1,
		inputReady: true,
		layout: &DisplayLayout{
			Current:  1,
			Displays: []Display{{ID: 1, Backing: Rectangle{Width: 1000, Height: 1000}}},
		},
	}
	client.size.Store(uint64(1000)<<32 | 1000)

	var wg sync.WaitGroup
	for g := range 4 {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := range 25 {
				_ = client.StartScrollMomentum(100+id, 200+i, 0, 120)
				if i%2 == 0 {
					client.StopScrollMomentum()
				} else {
					_ = client.SendScrollPhase(100, 200, 0, 5, PhaseBegan)
				}
			}
		}(g)
	}
	wg.Wait()
	client.StopScrollMomentum()

	cancel(io.EOF)
	box.Abort(io.EOF)
	<-writerDone
}

func TestScrollMomentumSubPixelTailAndZeroSuppression(t *testing.T) {
	t.Run("sub-pixel tail emits smooth monotonic fixed-point deltas without zero-delta continues", func(t *testing.T) {
		clientConn, serverConn := net.Pipe()
		defer clientConn.Close()
		defer serverConn.Close()

		ctx, cancel := context.WithCancelCause(context.Background())
		defer cancel(nil)
		box := outbox.New()
		writer := outbox.NewWriter(clientConn)
		writerDone := make(chan struct{})
		go func() {
			defer close(writerDone)
			_ = writer.Run(ctx, box)
		}()

		readDone := make(chan []byte, 1)
		go func() {
			var all []byte
			buf := make([]byte, 4096)
			for {
				n, err := serverConn.Read(buf)
				if n > 0 {
					all = append(all, buf[:n]...)
				}
				if err != nil {
					readDone <- all
					return
				}
			}
		}()

		client := &Client{
			logger:     slog.New(slog.DiscardHandler),
			conn:       clientConn,
			outbox:     box,
			writer:     writer,
			writerDone: writerDone,
			ctx:        ctx,
			cancel:     cancel,
			info:       acceptCommands(messageHIDReport, 0x17),
			mode:       ModeControl,
			scale:      1,
			inputReady: true,
			layout: &DisplayLayout{
				Current:  1,
				Displays: []Display{{ID: 1, Backing: Rectangle{Width: 1000, Height: 1000}}},
			},
		}
		client.size.Store(uint64(1000)<<32 | 1000)

		// 24 pt/s => 0.4 pt/frame (< 1 pt/frame so integer rounding used to emit 0,1,0,1...).
		if err := client.StartScrollMomentum(100, 200, 0, 24); err != nil {
			t.Fatalf("StartScrollMomentum failed: %v", err)
		}
		client.access.Lock()
		momentum := client.gestures.momentum
		client.access.Unlock()
		if momentum == nil {
			t.Fatal("expected active momentum")
		}

		select {
		case <-momentum.done:
		case <-time.After(2 * time.Second):
			t.Fatal("momentum did not finish naturally")
		}

		box.Close(nil)
		<-writerDone
		_ = clientConn.Close()
		wire := <-readDone

		events := parseRFBWireEvents(t, wire)
		if len(events) < 4 {
			t.Fatalf("got %d events (%+v), want begin + multiple smooth continues + end", len(events), events)
		}
		if events[0].momentum != momentumBegin {
			t.Fatalf("event[0].momentum = %d, want momentumBegin", events[0].momentum)
		}
		// 0.4 / 10 * 65536 = 2621
		if events[0].fixedY < 2600 || events[0].fixedY > 2650 {
			t.Fatalf("begin fixedY = %d, want ~2621 for 0.4pt sub-pixel delta", events[0].fixedY)
		}

		prevFixedY := events[0].fixedY
		continueCount := 0
		sumPointY := events[0].pointY
		for i := 1; i < len(events)-1; i++ {
			ev := events[i]
			if ev.momentum != momentumContinue {
				t.Fatalf("event[%d].momentum = %d, want momentumContinue", i, ev.momentum)
			}
			if ev.fixedX == 0 && ev.fixedY == 0 {
				t.Fatalf("event[%d] emitted zero-delta momentumContinue", i)
			}
			if ev.fixedY <= 0 || ev.fixedY >= prevFixedY {
				t.Fatalf("event[%d].fixedY = %d not smoothly decaying from %d", i, ev.fixedY, prevFixedY)
			}
			prevFixedY = ev.fixedY
			sumPointY += ev.pointY
			continueCount++
		}
		if continueCount < 5 {
			t.Fatalf("continueCount = %d, want >= 5 smooth tail ticks", continueCount)
		}
		if sumPointY < 2 {
			t.Fatalf("sumPointY = %d, want >= 2 accumulated integer points across sub-pixel tail", sumPointY)
		}
		last := events[len(events)-1]
		if last.momentum != momentumEnd || last.fixedX != 0 || last.fixedY != 0 {
			t.Fatalf("last event = %+v, want zero-delta momentumEnd", last)
		}
	})

	t.Run("zero fixed-point motion is suppressed", func(t *testing.T) {
		if scrollWheelHasMotion(0, 0) {
			t.Fatal("scrollWheelHasMotion(0, 0) = true, want false")
		}
		if scrollWheelHasMotion(0.0001, -0.0001) {
			t.Fatal("scrollWheelHasMotion(0.0001, -0.0001) = true, want false")
		}
		if !scrollWheelHasMotion(0, 0.01) {
			t.Fatal("scrollWheelHasMotion(0, 0.01) = false, want true")
		}

		conn := &writeRecordConn{writes: make(chan []byte, 32)}
		box := outbox.New()
		writer := outbox.NewWriter(conn)
		ctx, cancel := context.WithCancelCause(context.Background())
		writerDone := make(chan struct{})
		go func() {
			defer close(writerDone)
			_ = writer.Run(ctx, box)
		}()

		client := &Client{
			logger:     slog.New(slog.DiscardHandler),
			conn:       conn,
			outbox:     box,
			writer:     writer,
			writerDone: writerDone,
			ctx:        ctx,
			cancel:     cancel,
			info:       acceptCommands(0x17),
			mode:       ModeControl,
			scale:      1,
			inputReady: true,
			layout: &DisplayLayout{
				Current:  1,
				Displays: []Display{{ID: 1, Backing: Rectangle{Width: 1000, Height: 1000}}},
			},
		}
		client.size.Store(uint64(1000)<<32 | 1000)

		// Direct runMomentum with zero fixed-point motion must emit only momentumEnd, never a zero-delta continue.
		momentum := &scrollMomentum{stop: make(chan struct{}), done: make(chan struct{}), x: 100, y: 200}
		client.runMomentum(momentum, 0, 0.001, 0, 0)

		box.Close(nil)
		<-writerDone
		close(conn.writes)
		var wire []byte
		for chunk := range conn.writes {
			wire = append(wire, chunk...)
		}
		events := parseRFBWireEvents(t, wire)
		if len(events) != 1 || events[0].momentum != momentumEnd {
			t.Fatalf("events = %+v, want single momentumEnd with zero continue packets", events)
		}
	})
}
