package main

import (
	"context"
	"log"
	"net"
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
func (dc *DeviceController) Handle(ctx context.Context, req relay.DeviceControlRequest, remoteAddr net.Addr) (relay.DeviceControlResponse, error) {
	if err := relay.ValidateDeviceControlRequest(req); err != nil {
		return relay.DeviceControlResponse{OK: false, Error: err.Error()}, err
	}

	dc.mu.Lock()
	defer dc.mu.Unlock()

	switch req.Action {
	case relay.DeviceControlActionStatus:
		st, err := dc.readStatusLocked(ctx)
		if err != nil {
			return relay.DeviceControlResponse{OK: false, Error: err.Error()}, err
		}
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetBrightness:
		if err := dc.setBrightnessLocked(ctx, *req.Value); err != nil {
			st, _ := dc.readStatusLocked(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatusLocked(ctx)
		st.BrightnessPct = *req.Value
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetVolume:
		if err := dc.setVolumeLocked(ctx, req.Value, req.Muted); err != nil {
			st, _ := dc.readStatusLocked(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatusLocked(ctx)
		if req.Value != nil && st.VolumePct < 0 {
			st.VolumePct = *req.Value
		}
		if req.Muted != nil {
			st.Muted = *req.Muted
		}
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetDisplay:
		if err := dc.setDisplayLocked(ctx, *req.On); err != nil {
			st, _ := dc.readStatusLocked(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatusLocked(ctx)
		st.DisplayAsleep = !*req.On
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionSetCaffeinate:
		if err := dc.setCaffeinateLocked(ctx, *req.Enabled); err != nil {
			st, _ := dc.readStatusLocked(ctx)
			return relay.DeviceControlResponse{OK: false, Error: err.Error(), Status: st}, err
		}
		st, _ := dc.readStatusLocked(ctx)
		return relay.DeviceControlResponse{OK: true, Status: st}, nil

	case relay.DeviceControlActionRestart:
		if dc.logger != nil {
			dc.logger.Printf("device_control: restart requested by %v", remoteAddr)
		}
		st, _ := dc.readStatusLocked(ctx)
		if err := dc.scheduleRestartLocked(); err != nil {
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
