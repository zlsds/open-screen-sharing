package relay

import (
	"context"
	"errors"
	"net"
	"sync"
	"testing"
	"time"
)

func TestControlServerDeviceControlRPC(t *testing.T) {
	psk := []byte("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

	srv, err := NewControlServer("127.0.0.1:0", psk, func(req AnnounceRequest, _ net.Addr) (AnnounceResponse, error) {
		return AnnounceResponse{
			Accepted:     true,
			SessionID:    req.SessionID,
			RelayUDPPort: 5903,
			Mode:         req.Mode,
		}, nil
	})
	if err != nil {
		t.Fatalf("NewControlServer: %v", err)
	}
	defer srv.Close()

	var (
		mu             sync.Mutex
		brightness     = 72
		volume         = 45
		muted          = false
		displayAsleep  = false
		caffeinate     = "off"
		restartedCount = 0
	)

	srv.SetDeviceControlHandler(func(_ context.Context, req DeviceControlRequest, _ net.Addr) (DeviceControlResponse, error) {
		mu.Lock()
		defer mu.Unlock()

		switch req.Action {
		case DeviceControlActionStatus:
		case DeviceControlActionSetBrightness:
			brightness = *req.Value
		case DeviceControlActionSetVolume:
			if req.Value != nil {
				volume = *req.Value
			}
			if req.Muted != nil {
				muted = *req.Muted
			}
		case DeviceControlActionSetDisplay:
			displayAsleep = !*req.On
		case DeviceControlActionSetCaffeinate:
			if *req.Enabled {
				caffeinate = "oss"
			} else {
				caffeinate = "off"
			}
		case DeviceControlActionRestart:
			restartedCount++
		default:
			return DeviceControlResponse{}, ErrControlInvalidAction
		}

		return DeviceControlResponse{
			OK: true,
			Status: DeviceControlStatus{
				BrightnessPct:   brightness,
				VolumePct:       volume,
				Muted:           muted,
				DisplayAsleep:   displayAsleep,
				CaffeinateState: caffeinate,
				Transport:       "relay",
			},
		}, nil
	})

	go func() { _ = srv.Serve() }()

	client, err := NewControlClient(psk)
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	// 1. Query status.
	resp, err := client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionStatus,
	})
	if err != nil {
		t.Fatalf("status failed: %v", err)
	}
	if !resp.OK || resp.Status.BrightnessPct != 72 || resp.Status.VolumePct != 45 || resp.Status.Transport != "relay" {
		t.Fatalf("unexpected initial status: %+v", resp)
	}

	// 2. Set brightness.
	bVal := 88
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionSetBrightness,
		Value:  &bVal,
	})
	if err != nil || resp.Status.BrightnessPct != 88 {
		t.Fatalf("set_brightness failed: resp=%+v err=%v", resp, err)
	}

	// 3. Set volume & mute.
	vVal := 60
	mVal := true
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionSetVolume,
		Value:  &vVal,
		Muted:  &mVal,
	})
	if err != nil || resp.Status.VolumePct != 60 || !resp.Status.Muted {
		t.Fatalf("set_volume failed: resp=%+v err=%v", resp, err)
	}

	// 4. Mute-only update preserves volume.
	mFalse := false
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionSetVolume,
		Muted:  &mFalse,
	})
	if err != nil || resp.Status.VolumePct != 60 || resp.Status.Muted {
		t.Fatalf("mute-only set_volume failed: resp=%+v err=%v", resp, err)
	}

	// 5. Display Off -> Display On.
	off := false
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionSetDisplay,
		On:     &off,
	})
	if err != nil || !resp.Status.DisplayAsleep {
		t.Fatalf("set_display off failed: resp=%+v err=%v", resp, err)
	}
	on := true
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionSetDisplay,
		On:     &on,
	})
	if err != nil || resp.Status.DisplayAsleep {
		t.Fatalf("set_display on failed: resp=%+v err=%v", resp, err)
	}

	// 6. Caffeinate on/off.
	cOn := true
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action:  DeviceControlActionSetCaffeinate,
		Enabled: &cOn,
	})
	if err != nil || resp.Status.CaffeinateState != "oss" {
		t.Fatalf("set_caffeinate on failed: resp=%+v err=%v", resp, err)
	}

	// 7. Restart succeeds; shutdown is strictly forbidden.
	resp, err = client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionRestart,
	})
	if err != nil || !resp.OK {
		t.Fatalf("restart failed: resp=%+v err=%v", resp, err)
	}
	mu.Lock()
	rc := restartedCount
	mu.Unlock()
	if rc != 1 {
		t.Fatalf("expected restart count 1, got %d", rc)
	}

	if _, err := client.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: "shutdown",
	}); !errors.Is(err, ErrControlInvalidAction) {
		t.Fatalf("expected ErrControlInvalidAction for shutdown, got %v", err)
	}

	// 8. Wrong PSK must fail auth.
	wrongClient, err := NewControlClient([]byte("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"))
	if err != nil {
		t.Fatalf("wrongClient: %v", err)
	}
	if _, err := wrongClient.DeviceControl(ctx, srv.Addr().String(), DeviceControlRequest{
		Action: DeviceControlActionStatus,
	}); err == nil {
		t.Fatal("expected wrong PSK DeviceControl to fail")
	}

	// 9. Normal Announce still works on the same ControlServer.
	annResp, err := client.Announce(ctx, srv.Addr().String(), AnnounceRequest{
		SessionToken: "tok-1",
		SessionID:    0x1234,
		Mode:         ModePhase2FECRTX,
		Ports: RelayPorts{
			Video: RelayPortSpec{Port: 50000, Enabled: true},
		},
	})
	if err != nil || !annResp.Accepted {
		t.Fatalf("Announce after DeviceControl failed: resp=%+v err=%v", annResp, err)
	}
}
