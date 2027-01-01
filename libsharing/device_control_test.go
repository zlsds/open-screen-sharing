package libsharing

import (
	"context"
	"crypto/sha256"
	"net"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

func TestParseRelayPairOutput(t *testing.T) {
	validKey := "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"
	path, key, err := parseRelayPairOutput([]byte("PATH=/Library/Application Support/OSSRelay/psk.key\nKEY=" + validKey + "\n"))
	if err != nil {
		t.Fatalf("parseRelayPairOutput failed: %v", err)
	}
	if path != "/Library/Application Support/OSSRelay/psk.key" {
		t.Fatalf("unexpected path: %q", path)
	}
	if len(key) != 64 || !isValidRelayPSKHex(key) {
		t.Fatalf("unexpected key: %q", key)
	}
	if _, _, err := parseRelayPairOutput([]byte("PATH=/tmp/psk.key\nKEY=not-hex\n")); err == nil {
		t.Fatal("expected invalid PSK to fail")
	}
}

func TestParseSSHDeviceStatusOutput(t *testing.T) {
	// Unrelated pmset assertions (UURemote, AirPlayUIAgent, Amphetamine, caffeinate -w)
	// must NOT hijack the Caffeinate toggle when EXT_CAFF=0.
	out := `BRIGHT=65
VOL=output volume:42, input volume:50, alert volume:0, output muted:true
ASLEEP=1
OSS_ALIVE=0
OSS_PID=0
EXT_CAFF=0
PMSET_BEGIN
Listed by owning process:
   pid 376(powerd): [0x1] 01:00:00 PreventUserIdleSystemSleep named: "Powerd - Prevent sleep while display is on"
   pid 2413(UURemote): [0x2] 02:00:00 PreventUserIdleDisplaySleep named: "Keep Awake"
   pid 2361(AirPlayUIAgent): [0x3] 04:00:00 PreventUserIdleDisplaySleep named: "AirPlay"
Kernel Assertions: 0x0
PMSET_END
`
	res := parseSSHDeviceStatusOutput([]byte(out))
	if res.BrightnessPct != 65 || res.VolumePct != 42 || !res.Muted || !res.DisplayAsleep {
		t.Fatalf("unexpected parsed status: %+v", res)
	}
	if res.CaffeinateState != "off" || res.CaffeinateDetail != "" {
		t.Fatalf("expected unrelated pmset apps to report off, got state=%q detail=%q", res.CaffeinateState, res.CaffeinateDetail)
	}

	extOut := `BRIGHT=-1
VOL=output volume:50, output muted:false
ASLEEP=0
OSS_ALIVE=0
OSS_PID=0
EXT_CAFF=1
`
	resExt := parseSSHDeviceStatusOutput([]byte(extOut))
	if resExt.CaffeinateState != "external" || resExt.CaffeinateDetail != "caffeinate" {
		t.Fatalf("expected external caffeinate when EXT_CAFF=1, got state=%q detail=%q", resExt.CaffeinateState, resExt.CaffeinateDetail)
	}

	ossOut := `BRIGHT=-1
VOL=output volume:80, output muted:false
ASLEEP=0
OSS_ALIVE=1
OSS_PID=12345
EXT_CAFF=0
PMSET_BEGIN
PMSET_END
`
	res2 := parseSSHDeviceStatusOutput([]byte(ossOut))
	if res2.BrightnessPct != -1 || res2.VolumePct != 80 || res2.Muted || res2.DisplayAsleep {
		t.Fatalf("unexpected oss status: %+v", res2)
	}
	if res2.CaffeinateState != "oss" {
		t.Fatalf("expected oss caffeinate, got %q", res2.CaffeinateState)
	}
}

func TestDeviceControlRelayPrimary(t *testing.T) {
	pskHex := "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	srv, err := relay.NewControlServer("127.0.0.1:0", []byte(pskHex), func(req relay.AnnounceRequest, _ net.Addr) (relay.AnnounceResponse, error) {
		return relay.AnnounceResponse{Accepted: true, SessionID: req.SessionID}, nil
	})
	if err != nil {
		t.Fatalf("NewControlServer: %v", err)
	}
	defer srv.Close()

	var (
		mu         sync.Mutex
		brightness = 50
		volume     = 30
		muted      = false
		asleep     = false
		caff       = "off"
		restarts   = 0
	)
	srv.SetDeviceControlHandler(func(_ context.Context, req relay.DeviceControlRequest, _ net.Addr) (relay.DeviceControlResponse, error) {
		mu.Lock()
		defer mu.Unlock()
		switch req.Action {
		case relay.DeviceControlActionStatus:
		case relay.DeviceControlActionSetBrightness:
			brightness = *req.Value
		case relay.DeviceControlActionSetVolume:
			if req.Value != nil {
				volume = *req.Value
			}
			if req.Muted != nil {
				muted = *req.Muted
			}
		case relay.DeviceControlActionSetDisplay:
			asleep = !*req.On
		case relay.DeviceControlActionSetCaffeinate:
			if *req.Enabled {
				caff = "oss"
			} else {
				caff = "off"
			}
		case relay.DeviceControlActionRestart:
			restarts++
		}
		return relay.DeviceControlResponse{
			OK: true,
			Status: relay.DeviceControlStatus{
				BrightnessPct:   brightness,
				VolumePct:       volume,
				Muted:           muted,
				DisplayAsleep:   asleep,
				CaffeinateState: caff,
				Transport:       "relay",
			},
		}, nil
	})
	go func() { _ = srv.Serve() }()

	_, portStr, err := net.SplitHostPort(srv.Addr().String())
	if err != nil {
		t.Fatalf("SplitHostPort: %v", err)
	}
	port, _ := strconv.Atoi(portStr)

	target := DeviceControlTarget{
		Host:          "127.0.0.1",
		RelayEnabled:  true,
		RelayPSKHex:   pskHex,
		RelayCtrlPort: int32(port),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	st, err := DeviceControlGetStatus(ctx, target)
	if err != nil || st.Transport != "relay" || st.BrightnessPct != 50 || st.VolumePct != 30 {
		t.Fatalf("GetStatus failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlSetBrightness(ctx, target, 85)
	if err != nil || st.BrightnessPct != 85 {
		t.Fatalf("SetBrightness failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlSetVolume(ctx, target, 70)
	if err != nil || st.VolumePct != 70 {
		t.Fatalf("SetVolume failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlSetMuted(ctx, target, true)
	if err != nil || !st.Muted || st.VolumePct != 70 {
		t.Fatalf("SetMuted failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlSetDisplayOn(ctx, target, false)
	if err != nil || !st.DisplayAsleep {
		t.Fatalf("SetDisplayOn(false) failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlSetDisplayOn(ctx, target, true)
	if err != nil || st.DisplayAsleep {
		t.Fatalf("SetDisplayOn(true) failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlSetCaffeinate(ctx, target, true)
	if err != nil || st.CaffeinateState != "oss" {
		t.Fatalf("SetCaffeinate(true) failed: st=%+v err=%v", st, err)
	}

	st, err = DeviceControlRestart(ctx, target)
	if err != nil || st.Transport != "relay" {
		t.Fatalf("Restart failed: st=%+v err=%v", st, err)
	}
	mu.Lock()
	rc := restarts
	mu.Unlock()
	if rc != 1 {
		t.Fatalf("expected 1 restart, got %d", rc)
	}
}

type mockCloseableSSHClient struct {
	closed bool
}

func (m *mockCloseableSSHClient) Close() error {
	m.closed = true
	return nil
}

func TestCloseDeviceControlSessions(t *testing.T) {
	pool := newRemoteAppsSSHClientPool(time.Minute, 4, time.Now)
	c1 := &mockCloseableSSHClient{}
	c2 := &mockCloseableSSHClient{}
	h := sha256.Sum256([]byte("pw"))
	e1 := pool.putAndAcquire("192.168.1.10:22", "alice", h, "SHA256:a", nil, c1)
	e2 := pool.putAndAcquire("192.168.1.20:22", "alice", h, "SHA256:b", nil, c2)
	pool.release(e1, false)
	pool.release(e2, false)

	pool.closeMatchingHosts("192.168.1.10")
	if !c1.closed {
		t.Fatal("expected matching host client to be closed")
	}
	if c2.closed {
		t.Fatal("expected non-matching host client to remain open")
	}
	if pool.size() != 1 {
		t.Fatalf("expected pool size 1, got %d", pool.size())
	}
}
