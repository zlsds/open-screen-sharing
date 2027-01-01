package main

import (
	"context"
	"io"
	"log"
	"os/exec"
	"runtime"
	"strings"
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
