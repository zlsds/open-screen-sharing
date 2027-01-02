package main

import (
	"context"
	"fmt"
	"log"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

// DeviceController executes authenticated Mac hardware/system control requests
// received on oss-relayd's ControlServer. Shutdown is intentionally unsupported.
type DeviceController struct {
	mu     sync.Mutex
	logger *log.Logger
	plat   platformDeviceControl
}

// NewDeviceController constructs a DeviceController bound to the host OS backend.
func NewDeviceController(logger *log.Logger) *DeviceController {
	return &DeviceController{
		logger: logger,
	}
}

// Close releases any OSS-held power assertions or managed child processes.
func (dc *DeviceController) Close() error {
	dc.mu.Lock()
	defer dc.mu.Unlock()
	return dc.closeLocked()
}

// Handle implements relay.DeviceControlHandler.
// Slow external IO (m1ddc, osascript, ioreg, pmset) runs outside dc.mu so a
// stalled monitor/DDC call never blocks concurrent control or status requests.
func (dc *DeviceController) Handle(ctx context.Context, req relay.DeviceControlRequest, remoteAddr net.Addr) (relay.DeviceControlResponse, error) {
	if err := relay.ValidateDeviceControlRequest(req); err != nil {
		return relay.DeviceControlResponse{OK: false, Error: err.Error()}, err
	}

	switch req.Action {
	case relay.DeviceControlActionStatus:
		st, err := dc.readStatus(ctx)
		if err != nil {
			return relay.DeviceControlResponse{OK: false, Error: err.Error()}, err
		}
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetBrightness:
		if err := dc.setBrightness(ctx, *req.Value); err != nil {
			st, _ := dc.readStatus(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatus(ctx)
		st.BrightnessPct = *req.Value
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetVolume:
		if err := dc.setVolume(ctx, req.Value, req.Muted); err != nil {
			st, _ := dc.readStatus(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatus(ctx)
		if req.Value != nil && st.VolumePct < 0 {
			st.VolumePct = *req.Value
		}
		if req.Muted != nil {
			st.Muted = *req.Muted
		}
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetDisplay:
		if err := dc.setDisplay(ctx, *req.On); err != nil {
			st, _ := dc.readStatus(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatus(ctx)
		st.DisplayAsleep = !*req.On
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetCaffeinate:
		if err := dc.setCaffeinate(ctx, *req.Enabled); err != nil {
			st, _ := dc.readStatus(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatus(ctx)
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionRestart:
		if dc.logger != nil {
			dc.logger.Printf("device_control: restart requested by %v", remoteAddr)
		}
		st, _ := dc.readStatus(ctx)
		if err := dc.scheduleRestart(); err != nil {
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	default:
		return relay.DeviceControlResponse{OK: false, Error: relay.ErrControlInvalidAction.Error()}, relay.ErrControlInvalidAction
	}
}

// Benign macOS system daemons whose background PreventUserIdle* assertions are
// normal OS bookkeeping rather than an active user caffeinate session.
var ignoredAssertionProcesses = map[string]bool{
	"powerd":             true,
	"windowserver":       true,
	"hidd":               true,
	"coreaudiod":         true,
	"bluetoothd":         true,
	"usereventagent":     true,
	"apsd":               true,
	"mds":                true,
	"mds_stores":         true,
	"backupd":            true,
	"cloudd":             true,
	"nsurlsessiond":      true,
	"sharingd":           true,
	"screensharingd":     true,
	"screensharingagent": true,
	"loginwindow":        true,
	"airplayuiagent":     true,
	"launchd":            true,
	"kernel_task":        true,
}

// parsePmsetAssertions inspects `pmset -g assertions` output and reports
// whether a non-system external process holds a sleep-prevention assertion.
func parsePmsetAssertions(output string, ownPID int) (external bool, detail string) {
	inListed := false
	firstOther := ""
	for _, rawLine := range strings.Split(output, "\n") {
		line := strings.TrimSpace(rawLine)
		if strings.HasPrefix(line, "Listed by owning process:") {
			inListed = true
			continue
		}
		if strings.HasPrefix(line, "Kernel Assertions:") {
			break
		}
		if !inListed || !strings.HasPrefix(line, "pid ") {
			continue
		}

		isSleepAssertion := strings.Contains(line, "PreventUserIdleDisplaySleep") ||
			strings.Contains(line, "PreventUserIdleSystemSleep") ||
			strings.Contains(line, "NoIdleSleepAssertion") ||
			strings.Contains(line, "NoDisplaySleepAssertion")
		if !isSleepAssertion {
			continue
		}

		openParen := strings.IndexByte(line, '(')
		closeParen := strings.IndexByte(line, ')')
		if openParen <= 4 || closeParen <= openParen+1 {
			continue
		}
		pidStr := strings.TrimSpace(line[4:openParen])
		pid, err := strconv.Atoi(pidStr)
		if err == nil && ownPID > 0 && pid == ownPID {
			continue
		}
		procName := strings.TrimSpace(line[openParen+1 : closeParen])
		if procName == "" {
			continue
		}
		lower := strings.ToLower(procName)
		if ignoredAssertionProcesses[lower] {
			continue
		}
		if lower == "caffeinate" {
			return true, "caffeinate"
		}
		if firstOther == "" {
			firstOther = procName
		}
	}
	if firstOther != "" {
		return true, firstOther
	}
	return false, ""
}

// parseVolumeSettings parses `osascript -e 'get volume settings'`.
// Example: "output volume:31, input volume:69, alert volume:0, output muted:true"
func parseVolumeSettings(output string) (volumePct int, muted bool, ok bool) {
	volumePct = -1
	for _, part := range strings.Split(strings.TrimSpace(output), ",") {
		kv := strings.SplitN(strings.TrimSpace(part), ":", 2)
		if len(kv) != 2 {
			continue
		}
		k := strings.ToLower(strings.TrimSpace(kv[0]))
		v := strings.ToLower(strings.TrimSpace(kv[1]))
		switch k {
		case "output volume":
			if n, err := strconv.Atoi(v); err == nil {
				if n < 0 {
					n = 0
				}
				if n > 100 {
					n = 100
				}
				volumePct = n
				ok = true
			}
		case "output muted":
			if v == "true" {
				muted = true
				ok = true
			} else if v == "false" {
				muted = false
				ok = true
			}
		}
	}
	return volumePct, muted, ok
}

// parseIoregDisplayPowerState parses IOPowerManagement CurrentPowerState from
// IOMobileFramebufferShim (Apple Silicon: 0=asleep, >=1=awake) or
// IODisplayWrangler (Intel: <4=asleep, >=4=awake).
func parseIoregDisplayPowerState(output string, appleSilicon bool) (asleep bool, ok bool) {
	const needle = `"CurrentPowerState"=`
	idx := 0
	foundAny := false
	anyAwake := false
	for {
		pos := strings.Index(output[idx:], needle)
		if pos < 0 {
			break
		}
		start := idx + pos + len(needle)
		end := start
		for end < len(output) && output[end] >= '0' && output[end] <= '9' {
			end++
		}
		if end > start {
			if val, err := strconv.Atoi(output[start:end]); err == nil {
				foundAny = true
				if appleSilicon {
					if val >= 1 {
						anyAwake = true
					}
				} else {
					if val >= 4 {
						anyAwake = true
					}
				}
			}
		}
		idx = end
	}
	if !foundAny {
		return false, false
	}
	return !anyAwake, true
}

// DisplayTopologyEntry captures strictly read-only, privacy-safe geometry and
// power/mirror flags for one active CoreGraphics display (zero window titles,
// zero desktop content, zero PII).
type DisplayTopologyEntry struct {
	ID        uint32
	Main      bool
	Builtin   bool
	Online    bool
	Asleep    bool
	MirrorOf  uint32 // 0 (kCGNullDirectDisplay) when not mirroring
	BoundsX   int
	BoundsY   int
	BoundsW   int
	BoundsH   int
	PixelW    int
	PixelH    int
	RefreshHz float64
}

// DisplayTopologySnapshot is a read-only point-in-time list of active displays.
type DisplayTopologySnapshot struct {
	Supported bool
	Displays  []DisplayTopologyEntry
}

func compareDisplayTopology(current, baseline DisplayTopologySnapshot) (matchesBind bool, builtinBoundsMatch bool) {
	curMap := make(map[uint32]DisplayTopologyEntry, len(current.Displays))
	for _, d := range current.Displays {
		curMap[d.ID] = d
	}
	baseMap := make(map[uint32]DisplayTopologyEntry, len(baseline.Displays))
	for _, d := range baseline.Displays {
		baseMap[d.ID] = d
	}

	builtinBoundsMatch = true
	for id, bd := range baseMap {
		if !bd.Builtin {
			continue
		}
		cd, ok := curMap[id]
		if !ok ||
			cd.BoundsX != bd.BoundsX || cd.BoundsY != bd.BoundsY ||
			cd.BoundsW != bd.BoundsW || cd.BoundsH != bd.BoundsH ||
			cd.PixelW != bd.PixelW || cd.PixelH != bd.PixelH {
			builtinBoundsMatch = false
			break
		}
	}

	if len(curMap) != len(baseMap) {
		return false, builtinBoundsMatch
	}
	for id, bd := range baseMap {
		cd, ok := curMap[id]
		if !ok ||
			cd.Main != bd.Main ||
			cd.Builtin != bd.Builtin ||
			cd.Online != bd.Online ||
			cd.Asleep != bd.Asleep ||
			cd.MirrorOf != bd.MirrorOf ||
			cd.BoundsX != bd.BoundsX || cd.BoundsY != bd.BoundsY ||
			cd.BoundsW != bd.BoundsW || cd.BoundsH != bd.BoundsH ||
			cd.PixelW != bd.PixelW || cd.PixelH != bd.PixelH {
			return false, builtinBoundsMatch
		}
	}
	return true, builtinBoundsMatch
}

// formatDisplayTopologyLog formats a single compact, privacy-safe structured line
// for BIND, UNBIND, and post-teardown display topology observations.
func formatDisplayTopologyLog(phase string, sessionID uint32, gen uint64, snap DisplayTopologySnapshot, baseline *DisplayTopologySnapshot) string {
	var b strings.Builder
	fmt.Fprintf(&b, "display_topology phase=%s id=0x%08x gen=%d", phase, sessionID, gen)
	if !snap.Supported {
		b.WriteString(" supported=false")
		return b.String()
	}
	fmt.Fprintf(&b, " count=%d", len(snap.Displays))
	if baseline != nil && baseline.Supported {
		matchesBind, builtinBoundsMatch := compareDisplayTopology(snap, *baseline)
		fmt.Fprintf(&b, " bind_count=%d matches_bind=%t builtin_bounds_match=%t",
			len(baseline.Displays), matchesBind, builtinBoundsMatch)
	}

	entries := make([]DisplayTopologyEntry, len(snap.Displays))
	copy(entries, snap.Displays)
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].Main != entries[j].Main {
			return entries[i].Main
		}
		return entries[i].ID < entries[j].ID
	})

	b.WriteString(" displays=[")
	for i, d := range entries {
		if i > 0 {
			b.WriteByte(';')
		}
		fmt.Fprintf(&b, "id=%d(", d.ID)
		if d.Main {
			b.WriteString("main,")
		}
		if d.Builtin {
			b.WriteString("builtin,")
		} else {
			b.WriteString("ext,")
		}
		if d.Online {
			b.WriteString("online,")
		} else {
			b.WriteString("offline,")
		}
		if d.Asleep {
			b.WriteString("asleep")
		} else {
			b.WriteString("awake")
		}
		if d.MirrorOf != 0 {
			fmt.Fprintf(&b, ",mirror=%d", d.MirrorOf)
		}
		fmt.Fprintf(&b, ",bounds=%d,%d,%dx%d,px=%dx%d",
			d.BoundsX, d.BoundsY, d.BoundsW, d.BoundsH, d.PixelW, d.PixelH)
		if d.RefreshHz > 0 {
			fmt.Fprintf(&b, "@%.1fHz", d.RefreshHz)
		}
		b.WriteByte(')')
	}
	b.WriteByte(']')
	return b.String()
}
