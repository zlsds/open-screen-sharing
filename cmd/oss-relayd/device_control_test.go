package main

import (
	"bytes"
	"context"
	"io"
	"log"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

func TestParsePmsetAssertions(t *testing.T) {
	sample := `2027-01-01 17:44:18 +0800
Listed by owning process:
   pid 376(powerd): [0x0003bb700001a3de] 02:55:38 PreventUserIdleSystemSleep named: "Powerd - Prevent sleep while display is on"
   pid 435(WindowServer): [0x0003e47400098f68] 00:00:00 UserIsActive named: "tickle"
   pid 2361(AirPlayUIAgent): [0x00019a660005a577] 41:41:08 PreventUserIdleDisplaySleep named: "airplay"
Kernel Assertions: 0x124=USB`

	if ext, detail := parsePmsetAssertions(sample, 999); ext || detail != "" {
		t.Fatalf("expected system daemons to be ignored, got ext=%v detail=%q", ext, detail)
	}

	withExternalApp := `Listed by owning process:
   pid 376(powerd): [0x1] 00:10:00 PreventUserIdleSystemSleep named: "powerd"
   pid 2413(Amphetamine): [0x2] 01:00:00 PreventUserIdleDisplaySleep named: "Keep Awake"
Kernel Assertions: 0x0`

	ext, detail := parsePmsetAssertions(withExternalApp, 999)
	if !ext || detail != "Amphetamine" {
		t.Fatalf("expected Amphetamine external assertion, got ext=%v detail=%q", ext, detail)
	}

	withCaffeinate := `Listed by owning process:
   pid 2413(Amphetamine): [0x2] 01:00:00 PreventUserIdleDisplaySleep named: "Keep Awake"
   pid 5470(caffeinate): [0x3] 02:00:00 PreventUserIdleSystemSleep named: "caffeinate command-line tool"
Kernel Assertions: 0x0`

	ext, detail = parsePmsetAssertions(withCaffeinate, 999)
	if !ext || detail != "caffeinate" {
		t.Fatalf("expected caffeinate to take priority, got ext=%v detail=%q", ext, detail)
	}

	// Own PID must be ignored when checking external assertions.
	onlyOwn := `Listed by owning process:
   pid 777(oss-relayd): [0x4] 00:01:00 PreventUserIdleDisplaySleep named: "Open Screen Sharing Caffeinate"
Kernel Assertions: 0x0`
	if ext, detail := parsePmsetAssertions(onlyOwn, 777); ext || detail != "" {
		t.Fatalf("expected own PID to be ignored, got ext=%v detail=%q", ext, detail)
	}
}

func TestParseVolumeSettings(t *testing.T) {
	vol, muted, ok := parseVolumeSettings("output volume:31, input volume:69, alert volume:0, output muted:true\n")
	if !ok || vol != 31 || !muted {
		t.Fatalf("unexpected parseVolumeSettings: vol=%d muted=%v ok=%v", vol, muted, ok)
	}
	vol, muted, ok = parseVolumeSettings("output volume:missing value, input volume:50, alert volume:0, output muted:false")
	if !ok || vol != -1 || muted {
		t.Fatalf("unexpected missing volume parse: vol=%d muted=%v ok=%v", vol, muted, ok)
	}
}

func TestParseIoregDisplayPowerState(t *testing.T) {
	awakeAS := `"IOPowerManagement" = {"CapabilityFlags"=32768,"MaxPowerState"=1,"CurrentPowerState"=1}`
	if asleep, ok := parseIoregDisplayPowerState(awakeAS, true); !ok || asleep {
		t.Fatalf("expected Apple Silicon awake, got asleep=%v ok=%v", asleep, ok)
	}
	asleepAS := `"IOPowerManagement" = {"CapabilityFlags"=32768,"MaxPowerState"=1,"CurrentPowerState"=0}`
	if asleep, ok := parseIoregDisplayPowerState(asleepAS, true); !ok || !asleep {
		t.Fatalf("expected Apple Silicon asleep, got asleep=%v ok=%v", asleep, ok)
	}
	awakeIntel := `"IOPowerManagement" = {"CurrentPowerState"=4}`
	if asleep, ok := parseIoregDisplayPowerState(awakeIntel, false); !ok || asleep {
		t.Fatalf("expected Intel awake, got asleep=%v ok=%v", asleep, ok)
	}
	asleepIntel := `"IOPowerManagement" = {"CurrentPowerState"=1}`
	if asleep, ok := parseIoregDisplayPowerState(asleepIntel, false); !ok || !asleep {
		t.Fatalf("expected Intel asleep, got asleep=%v ok=%v", asleep, ok)
	}
}

func TestDaemonDeviceControlStatusRPC(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only live status check")
	}
	if _, _, err := DiscoverLocalSourceIP(""); err != nil {
		t.Skipf("no non-loopback IPv4 interface: %v", err)
	}
	pskHex, err := GeneratePSKHex()
	if err != nil {
		t.Fatalf("GeneratePSKHex: %v", err)
	}
	d, err := NewDaemon(Config{
		RFBListen:     "127.0.0.1:0",
		RFBUpstream:   "127.0.0.1:5900",
		ControlListen: "127.0.0.1:0",
		VideoListen:   "127.0.0.1:0",
		AudioListen:   "127.0.0.1:0",
		PSK:           []byte(pskHex),
		Logger:        log.New(io.Discard, "", 0),
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	d.Start()
	defer d.Close()

	client, err := relay.NewControlClient([]byte(pskHex))
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	resp, err := client.DeviceControl(ctx, d.ControlAddr().String(), relay.DeviceControlRequest{
		Action: relay.DeviceControlActionStatus,
	})
	if err != nil {
		t.Fatalf("DeviceControl status failed: %v", err)
	}
	if !resp.OK || resp.Status.Transport != "relay" {
		t.Fatalf("unexpected status response: %+v", resp)
	}
	if resp.Status.CaffeinateState != "off" && resp.Status.CaffeinateState != "oss" && resp.Status.CaffeinateState != "external" {
		t.Fatalf("invalid caffeinate state: %q", resp.Status.CaffeinateState)
	}
	t.Logf("live darwin relay status: %+v", resp.Status)
}

func TestParseExternalCaffeinatePIDs(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only ps parser test")
	}
	sample := `
  5470 /usr/bin/caffeinate -dmi
  5471 /usr/bin/caffeinate
  5472 /usr/bin/caffeinate -i -w 68819
  5473 /usr/bin/caffeinate -iw 68819
  5474 /usr/bin/caffeinate -w68819
  5475 /usr/bin/caffeinate -d /usr/bin/watch
  5476 /usr/bin/caffeinate -t 3600
  5477 /usr/bin/caffeinate -d -- /bin/sh -c "echo -w"
  5478 /Applications/UURemote.app/Contents/MacOS/UURemote
  5479 /System/Library/CoreServices/AirPlayUIAgent.app/Contents/MacOS/AirPlayUIAgent
  5480 /usr/bin/caffeinate -dmi
`
	all, standalone := parseExternalCaffeinatePIDs(sample, 5480)
	wantAll := []int{5470, 5471, 5472, 5473, 5474, 5475, 5476, 5477}
	wantStandalone := []int{5470, 5471, 5475, 5476, 5477}

	if len(all) != len(wantAll) {
		t.Fatalf("all PIDs mismatch: got %v want %v", all, wantAll)
	}
	for i := range wantAll {
		if all[i] != wantAll[i] {
			t.Fatalf("all[%d] = %d, want %d (full=%v)", i, all[i], wantAll[i], all)
		}
	}
	if len(standalone) != len(wantStandalone) {
		t.Fatalf("standalone PIDs mismatch: got %v want %v", standalone, wantStandalone)
	}
	for i := range wantStandalone {
		if standalone[i] != wantStandalone[i] {
			t.Fatalf("standalone[%d] = %d, want %d (full=%v)", i, standalone[i], wantStandalone[i], standalone)
		}
	}
}

func TestDaemonDeviceControlCaffeinateToggle(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only caffeinate toggle check")
	}
	dc := NewDeviceController(log.New(io.Discard, "", 0))
	defer dc.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. Enable OSS caffeinate -> status MUST immediately report "oss".
	en := true
	resp, err := dc.Handle(ctx, relay.DeviceControlRequest{
		Action:  relay.DeviceControlActionSetCaffeinate,
		Enabled: &en,
	}, nil)
	if err != nil || !resp.OK {
		t.Fatalf("SetCaffeinate(true) failed: resp=%+v err=%v", resp, err)
	}
	if resp.Status.CaffeinateState != "oss" {
		t.Fatalf("expected CaffeinateState=oss after enable, got %q (%q)", resp.Status.CaffeinateState, resp.Status.CaffeinateDetail)
	}

	stResp, err := dc.Handle(ctx, relay.DeviceControlRequest{Action: relay.DeviceControlActionStatus}, nil)
	if err != nil || stResp.Status.CaffeinateState != "oss" {
		t.Fatalf("status while enabled: st=%+v err=%v", stResp, err)
	}

	// Verify pmset reports our active assertion (in CGO mode via IOPMAssertionCreateWithName).
	if out, perr := exec.CommandContext(ctx, "/usr/bin/pmset", "-g", "assertions").Output(); perr == nil {
		text := string(out)
		if !strings.Contains(text, "Open Screen Sharing Caffeinate") && !strings.Contains(text, "caffeinate command-line tool") {
			t.Logf("warning: pmset assertions did not list OSS assertion:\n%s", text)
		}
	}

	// 2. Disable OSS caffeinate -> releases ONLY OSS assertion without touching external user caffeinate.
	dis := false
	resp, err = dc.Handle(ctx, relay.DeviceControlRequest{
		Action:  relay.DeviceControlActionSetCaffeinate,
		Enabled: &dis,
	}, nil)
	if err != nil || !resp.OK {
		t.Fatalf("SetCaffeinate(false) failed: resp=%+v err=%v", resp, err)
	}
	_, preExistingStandalone := findExternalCaffeinatePIDs(ctx, 0)
	wantAfterDisable := "off"
	if len(preExistingStandalone) > 0 {
		wantAfterDisable = "external"
	}
	if resp.Status.CaffeinateState != wantAfterDisable {
		t.Fatalf("expected CaffeinateState=%q after disable, got %q (detail=%q)", wantAfterDisable, resp.Status.CaffeinateState, resp.Status.CaffeinateDetail)
	}
}

func TestFormatDisplayTopologyLog(t *testing.T) {
	bind := DisplayTopologySnapshot{
		Supported: true,
		Displays: []DisplayTopologyEntry{
			{
				ID:        1,
				Main:      true,
				Builtin:   true,
				Online:    true,
				Asleep:    false,
				BoundsX:   0,
				BoundsY:   0,
				BoundsW:   1728,
				BoundsH:   1117,
				PixelW:    3456,
				PixelH:    2234,
				RefreshHz: 120.0,
			},
		},
	}

	bindLine := formatDisplayTopologyLog("bind", 0x12345678, 1, bind, nil)
	if strings.Contains(bindLine, "\n") {
		t.Fatalf("expected single-line log, got %q", bindLine)
	}
	wantBindSubstrings := []string{
		"display_topology phase=bind id=0x12345678 gen=1 count=1",
		"id=1(main,builtin,online,awake,bounds=0,0,1728x1117,px=3456x2234@120.0Hz)",
	}
	for _, want := range wantBindSubstrings {
		if !strings.Contains(bindLine, want) {
			t.Fatalf("bind line %q missing %q", bindLine, want)
		}
	}

	// Simulate virtual display lingering on immediate unbind while builtin bounds stay intact.
	lingeringVirtual := DisplayTopologySnapshot{
		Supported: true,
		Displays: []DisplayTopologyEntry{
			bind.Displays[0],
			{
				ID:        4,
				Main:      false,
				Builtin:   false,
				Online:    true,
				Asleep:    false,
				BoundsX:   1728,
				BoundsY:   0,
				BoundsW:   1210,
				BoundsH:   834,
				PixelW:    2420,
				PixelH:    1668,
				RefreshHz: 60.0,
			},
		},
	}
	unbindLine := formatDisplayTopologyLog("unbind", 0x12345678, 1, lingeringVirtual, &bind)
	if !strings.Contains(unbindLine, "count=2 bind_count=1 matches_bind=false builtin_bounds_match=true") {
		t.Fatalf("unexpected unbind comparison line: %q", unbindLine)
	}

	// Simulate macOS 27 Space/bounds clipping on builtin display.
	clippedBuiltin := DisplayTopologySnapshot{
		Supported: true,
		Displays: []DisplayTopologyEntry{
			{
				ID:        1,
				Main:      true,
				Builtin:   true,
				Online:    true,
				Asleep:    false,
				BoundsX:   0,
				BoundsY:   0,
				BoundsW:   1210,
				BoundsH:   834,
				PixelW:    2420,
				PixelH:    1668,
				RefreshHz: 120.0,
			},
		},
	}
	clippedLine := formatDisplayTopologyLog("unbind_post_1500ms", 0x12345678, 1, clippedBuiltin, &bind)
	if !strings.Contains(clippedLine, "matches_bind=false builtin_bounds_match=false") {
		t.Fatalf("expected builtin_bounds_match=false for clipped display, got %q", clippedLine)
	}

	// Clean restore matches bind completely.
	restoredLine := formatDisplayTopologyLog("unbind_post_1500ms", 0x12345678, 1, bind, &bind)
	if !strings.Contains(restoredLine, "matches_bind=true builtin_bounds_match=true") {
		t.Fatalf("expected full match on restored topology, got %q", restoredLine)
	}

	// Unsupported stub format.
	stubLine := formatDisplayTopologyLog("bind", 0x00000001, 2, DisplayTopologySnapshot{Supported: false}, nil)
	if stubLine != "display_topology phase=bind id=0x00000001 gen=2 supported=false" {
		t.Fatalf("unexpected unsupported line: %q", stubLine)
	}
}

func TestSnapshotDisplayTopologyLive(t *testing.T) {
	snap := snapshotDisplayTopology()
	line := formatDisplayTopologyLog("bind", 0x00000042, 1, snap, nil)
	if strings.Contains(line, "\n") {
		t.Fatalf("expected single-line snapshot log, got %q", line)
	}
	if snap.Supported {
		for _, d := range snap.Displays {
			if d.BoundsW < 0 || d.BoundsH < 0 || d.PixelW < 0 || d.PixelH < 0 {
				t.Fatalf("invalid negative dimensions in display snapshot: %+v", d)
			}
		}
	}
	t.Logf("live display topology snapshot: %s", line)
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.buf.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.buf.String()
}

func TestDaemonDisplayTopologyBindUnbindAndDelayedCheck(t *testing.T) {
	if _, _, err := DiscoverLocalSourceIP(""); err != nil {
		t.Skipf("no active non-loopback IPv4 interface: %v", err)
	}
	psk, err := GeneratePSKHex()
	if err != nil {
		t.Fatalf("GeneratePSKHex: %v", err)
	}

	var logBuf syncBuffer
	d, err := NewDaemon(Config{
		RFBListen:     "127.0.0.1:0",
		RFBUpstream:   "127.0.0.1:5900",
		ControlListen: "127.0.0.1:0",
		VideoListen:   "127.0.0.1:0",
		AudioListen:   "127.0.0.1:0",
		PSK:           []byte(psk),
		Logger:        log.New(&logBuf, "", 0),
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}

	baseSnap := DisplayTopologySnapshot{
		Supported: true,
		Displays: []DisplayTopologyEntry{
			{ID: 1, Main: true, Builtin: true, Online: true, BoundsW: 1728, BoundsH: 1117, PixelW: 3456, PixelH: 2234, RefreshHz: 120},
		},
	}
	duringUnbindSnap := DisplayTopologySnapshot{
		Supported: true,
		Displays: []DisplayTopologyEntry{
			baseSnap.Displays[0],
			{ID: 9, Online: true, BoundsX: 1728, BoundsW: 1210, BoundsH: 834, PixelW: 2420, PixelH: 1668, RefreshHz: 60},
		},
	}
	var snapMu sync.Mutex
	snapCalls := 0
	d.displaySnapshotFn = func() DisplayTopologySnapshot {
		snapMu.Lock()
		defer snapMu.Unlock()
		snapCalls++
		switch snapCalls {
		case 1:
			return baseSnap
		case 2:
			return duringUnbindSnap
		default:
			return baseSnap
		}
	}
	d.postUnbindTopologyDelay = 40 * time.Millisecond
	d.Start()
	defer d.Close()

	_, videoPort := allocUnprivilegedLoopbackUDP(t)
	cli, err := relay.NewControlClient([]byte(psk))
	if err != nil {
		t.Fatalf("NewControlClient: %v", err)
	}
	sess, _, err := cli.OpenSession(context.Background(), d.ControlAddr().String(), relay.AnnounceRequest{
		SessionToken: "topo-test",
		SessionID:    0xCAFE0001,
		Generation:   1,
		Mode:         relay.ModePhase2FECRTX,
		Ports: relay.RelayPorts{
			Video: relay.RelayPortSpec{Port: videoPort, Enabled: true},
		},
	})
	if err != nil {
		t.Fatalf("OpenSession: %v", err)
	}
	_ = sess.Close()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		out := logBuf.String()
		if strings.Contains(out, "phase=bind") &&
			strings.Contains(out, "phase=unbind ") &&
			strings.Contains(out, "phase=unbind_post_1500ms") {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	out := logBuf.String()
	if !strings.Contains(out, "display_topology phase=bind id=0xcafe0001 gen=1 count=1") {
		t.Fatalf("missing bind topology log:\n%s", out)
	}
	if !strings.Contains(out, "display_topology phase=unbind id=0xcafe0001 gen=1 count=2 bind_count=1 matches_bind=false builtin_bounds_match=true") {
		t.Fatalf("missing unbind topology log:\n%s", out)
	}
	if !strings.Contains(out, "display_topology phase=unbind_post_1500ms id=0xcafe0001 gen=1 count=1 bind_count=1 matches_bind=true builtin_bounds_match=true") {
		t.Fatalf("missing delayed post-unbind topology log:\n%s", out)
	}
}

func TestParseKernProcArgs2AndCGSLoginGuard(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only procargs2 and CGS guard test")
	}

	// Build a synthetic KERN_PROCARGS2 payload: argc=3, exec_path="/usr/bin/caffeinate",
	// argv=["/usr/bin/caffeinate", "-i", "-w", "12345"] (wait flag -> NOT standalone).
	buildProcArgs := func(execPath string, argv []string) []byte {
		var buf bytes.Buffer
		argc := uint32(len(argv))
		buf.Write([]byte{byte(argc), byte(argc >> 8), byte(argc >> 16), byte(argc >> 24)})
		buf.WriteString(execPath)
		buf.Write([]byte{0, 0, 0}) // exec_path NUL + padding
		for _, a := range argv {
			buf.WriteString(a)
			buf.WriteByte(0)
		}
		return buf.Bytes()
	}

	rawWait := buildProcArgs("/usr/bin/caffeinate", []string{"/usr/bin/caffeinate", "-i", "-w", "12345"})
	args, ok := parseKernProcArgs2(rawWait)
	if !ok || len(args) != 4 {
		t.Fatalf("parseKernProcArgs2(wait) = (%v, %v), want 4 args", args, ok)
	}
	if isStandaloneCaffeinateArgs(args[1:]) {
		t.Fatalf("expected -w caffeinate args %v to be classified non-standalone", args[1:])
	}

	rawStandalone := buildProcArgs("/usr/bin/caffeinate", []string{"/usr/bin/caffeinate", "-dmi"})
	args, ok = parseKernProcArgs2(rawStandalone)
	if !ok || len(args) != 2 {
		t.Fatalf("parseKernProcArgs2(standalone) = (%v, %v), want 2 args", args, ok)
	}
	if !isStandaloneCaffeinateArgs(args[1:]) {
		t.Fatalf("expected -dmi caffeinate args %v to be classified standalone", args[1:])
	}

	// CGS login guard: when no GUI user is logged into /dev/console,
	// snapshotDisplayTopology must safely return Supported=false without calling CGS.
	origFn := hasConsoleGUIUserFn
	hasConsoleGUIUserFn = func() bool { return false }
	t.Cleanup(func() { hasConsoleGUIUserFn = origFn })

	snap := snapshotDisplayTopology()
	if snap.Supported {
		t.Fatalf("expected Supported=false when no console GUI user is logged in, got %+v", snap)
	}
}

func TestDeviceControllerConcurrentStatusAndCaffeinateRaceFree(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only concurrent device control test")
	}
	dc := NewDeviceController(log.New(io.Discard, "", 0))
	defer dc.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	var wg sync.WaitGroup
	for i := range 4 {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			if idx%2 == 0 {
				resp, err := dc.Handle(ctx, relay.DeviceControlRequest{
					Action: relay.DeviceControlActionStatus,
				}, nil)
				if err != nil || !resp.OK {
					t.Errorf("concurrent Status[%d] failed: resp=%+v err=%v", idx, resp, err)
				}
			} else {
				en := true
				resp, err := dc.Handle(ctx, relay.DeviceControlRequest{
					Action:  relay.DeviceControlActionSetCaffeinate,
					Enabled: &en,
				}, nil)
				if err != nil || !resp.OK {
					t.Errorf("concurrent SetCaffeinate[%d] failed: resp=%+v err=%v", idx, resp, err)
				}
			}
		}(i)
	}
	wg.Wait()

	dis := false
	if resp, err := dc.Handle(ctx, relay.DeviceControlRequest{
		Action:  relay.DeviceControlActionSetCaffeinate,
		Enabled: &dis,
	}, nil); err != nil || !resp.OK {
		t.Fatalf("final disable caffeinate failed: resp=%+v err=%v", resp, err)
	}
}
