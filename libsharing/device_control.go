package libsharing

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

const (
	deviceControlRelayFastTimeout     = 400 * time.Millisecond
	deviceControlRelayOnlyTimeout     = 1500 * time.Millisecond
	deviceControlSSHCommandTimeout    = 4 * time.Second
	deviceControlSSHIdleTTL           = 90 * time.Second
	deviceControlSSHMaxPoolEntries    = 4
	deviceControlSSHCaffeinatePIDFile = "/tmp/oss-device-caffeinate.pid"
)

var defaultDeviceControlSSHPool = newRemoteAppsSSHClientPool(deviceControlSSHIdleTTL, deviceControlSSHMaxPoolEntries, time.Now)

// DeviceControlTarget configures both the primary oss-relayd endpoint and the
// automatic SSH fallback credentials for inline device control.
type DeviceControlTarget struct {
	Host           string
	SSHPort        int32
	Username       string
	Password       string
	TrustedHostKey string
	RelayEnabled   bool
	RelayPSKHex    string
	RelayCtrlPort  int32
}

// DeviceControlResult holds the live Mac hardware/power state and transport telemetry.
type DeviceControlResult struct {
	BrightnessPct      int32
	VolumePct          int32
	Muted              bool
	DisplayAsleep      bool
	CaffeinateState    string
	CaffeinateDetail   string
	Transport          string
	RTTMillis          int32
	HostKeyFingerprint string
	Partial            bool
}

// CloseDeviceControlSessions closes cached persistent SSH sessions opened for
// inline device control. Passing an empty host closes all control SSH sessions.
func CloseDeviceControlSessions(host string) {
	trimmed := strings.TrimSpace(host)
	if trimmed == "" {
		defaultDeviceControlSSHPool.closeAll()
		return
	}
	dialHost := resolveDialHost(context.Background(), trimmed)
	defaultDeviceControlSSHPool.closeMatchingHosts(trimmed, dialHost)
}

func (p *remoteAppsSSHClientPool) closeMatchingHosts(hosts ...string) {
	targets := make(map[string]struct{}, len(hosts))
	for _, h := range hosts {
		h = strings.TrimSpace(strings.ToLower(h))
		if h != "" {
			targets[h] = struct{}{}
		}
	}
	if len(targets) == 0 {
		return
	}

	var toClose []remoteAppsSSHClient
	p.mu.Lock()
	for key, entry := range p.entries {
		entryHost, _, err := net.SplitHostPort(key.dialAddr)
		if err != nil {
			entryHost = key.dialAddr
		}
		if _, match := targets[strings.ToLower(strings.TrimSpace(entryHost))]; !match {
			continue
		}
		entry.evicted = true
		delete(p.entries, key)
		if entry.inUse == 0 && entry.closer != nil {
			toClose = append(toClose, entry.closer)
		}
	}
	p.mu.Unlock()
	closeSSHClients(toClose)
}

func (t DeviceControlTarget) hasRelay() bool {
	return t.RelayEnabled && isValidRelayPSKHex(t.RelayPSKHex)
}

func (t DeviceControlTarget) hasSSH() bool {
	return strings.TrimSpace(t.Username) != "" && t.Password != ""
}

func (t DeviceControlTarget) effectiveRelayControlPort() int32 {
	if t.RelayCtrlPort > 0 && t.RelayCtrlPort <= 65535 {
		return t.RelayCtrlPort
	}
	return defaultRelayControlPort
}

func tryRelayDeviceControl(
	ctx context.Context,
	target DeviceControlTarget,
	req relay.DeviceControlRequest,
) (DeviceControlResult, error) {
	trimmedHost := strings.TrimSpace(target.Host)
	if trimmedHost == "" {
		return DeviceControlResult{}, errors.New("host is required")
	}
	psk := strings.TrimSpace(target.RelayPSKHex)
	client, err := relay.NewControlClient([]byte(psk))
	if err != nil {
		return DeviceControlResult{}, err
	}

	timeout := deviceControlRelayFastTimeout
	if !target.hasSSH() {
		timeout = deviceControlRelayOnlyTimeout
	}
	relayCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	dialHost := resolveDialHost(relayCtx, trimmedHost)
	ctrlAddr := net.JoinHostPort(dialHost, strconv.Itoa(int(target.effectiveRelayControlPort())))

	t0 := time.Now()
	resp, err := client.DeviceControl(relayCtx, ctrlAddr, req)
	rttMs := int32(time.Since(t0).Milliseconds())
	if err != nil {
		return DeviceControlResult{}, err
	}
	return DeviceControlResult{
		BrightnessPct:    int32(resp.Status.BrightnessPct),
		VolumePct:        int32(resp.Status.VolumePct),
		Muted:            resp.Status.Muted,
		DisplayAsleep:    resp.Status.DisplayAsleep,
		CaffeinateState:  resp.Status.CaffeinateState,
		CaffeinateDetail: resp.Status.CaffeinateDetail,
		Transport:        "relay",
		RTTMillis:        rttMs,
		Partial:          false,
	}, nil
}

const sshCheckOSSAliveSnippet = `OSS_PID=0
OSS_ALIVE=0
if [ -f ` + deviceControlSSHCaffeinatePIDFile + ` ]; then
  OSS_PID=$(tr -dc '0-9' < ` + deviceControlSSHCaffeinatePIDFile + ` 2>/dev/null || echo 0)
  if [ -n "$OSS_PID" ] && [ "$OSS_PID" -gt 0 ] && kill -0 "$OSS_PID" 2>/dev/null; then
    ARGV0=$(/bin/ps -p "$OSS_PID" -o args= 2>/dev/null | awk '{print $1}')
    if [ "$(/usr/bin/basename "$ARGV0" 2>/dev/null)" = "caffeinate" ]; then OSS_ALIVE=1; fi
  fi
fi`

const sshDetectStandaloneCaffeinateSnippet = `EXT_CAFF=0
while read -r pid argv0 rest; do
  [ -z "$pid" ] && continue
  [ "$pid" = "$OSS_PID" ] && continue
  if [ "$(/usr/bin/basename "$argv0" 2>/dev/null)" = "caffeinate" ]; then
    HAS_W=0
    SKIP_NEXT=0
    for tok in $rest; do
      if [ "$SKIP_NEXT" = "1" ]; then SKIP_NEXT=0; continue; fi
      case "$tok" in
        --) break ;;
        -t) SKIP_NEXT=1 ;;
        -*)
          case "$tok" in
            -*w*) HAS_W=1; break ;;
          esac
          ;;
        *) break ;;
      esac
    done
    if [ "$HAS_W" = "0" ]; then EXT_CAFF=1; break; fi
  fi
done <<EOF_CAFF
$(/bin/ps -axo pid=,args= 2>/dev/null || true)
EOF_CAFF`

// Single-roundtrip SSH status script: volume, brightness (m1ddc if present),
// live display sleep state (Apple Silicon + Intel + JXA), and standalone
// caffeinate detection via untruncated `ps -axo pid=,args=` (excluding `-w`).
const sshDeviceStatusScript = `BRIGHT=-1
for b in /opt/homebrew/bin/m1ddc /usr/local/bin/m1ddc; do
  if [ -x "$b" ]; then
    v=$("$b" get luminance 2>/dev/null | tr -dc '0-9')
    if [ -n "$v" ]; then BRIGHT=$v; fi
    break
  fi
done
VOL=$(/usr/bin/osascript -e 'get volume settings' 2>/dev/null || true)
ASLEEP=-1
MFB=$(/usr/sbin/ioreg -r -c IOMobileFramebufferShim -d 1 2>/dev/null | grep -o '"CurrentPowerState"=[0-9]*' || true)
if [ -n "$MFB" ]; then
  if echo "$MFB" | grep -qE '=[1-9]'; then ASLEEP=0; else ASLEEP=1; fi
else
  WRG=$(/usr/sbin/ioreg -n IODisplayWrangler -r 2>/dev/null | grep -o '"CurrentPowerState"=[0-9]*' | head -n 1 || true)
  if [ -n "$WRG" ]; then
    WVAL=$(echo "$WRG" | tr -dc '0-9')
    if [ -n "$WVAL" ] && [ "$WVAL" -lt 4 ]; then ASLEEP=1; else ASLEEP=0; fi
  else
    JXA=$(/usr/bin/osascript -l JavaScript -e 'ObjC.import("CoreGraphics"); Boolean($.CGDisplayIsAsleep($.CGMainDisplayID()))' 2>/dev/null || true)
    if [ "$JXA" = "true" ]; then ASLEEP=1; else ASLEEP=0; fi
  fi
fi
` + sshCheckOSSAliveSnippet + `
` + sshDetectStandaloneCaffeinateSnippet + `
printf 'BRIGHT=%s\nVOL=%s\nASLEEP=%s\nOSS_ALIVE=%s\nOSS_PID=%s\nEXT_CAFF=%s\n' "$BRIGHT" "$VOL" "$ASLEEP" "$OSS_ALIVE" "$OSS_PID" "$EXT_CAFF"`

const sshDeviceCaffeinateStatusScript = sshCheckOSSAliveSnippet + `
` + sshDetectStandaloneCaffeinateSnippet + `
printf 'OSS_ALIVE=%s\nOSS_PID=%s\nEXT_CAFF=%s\n' "$OSS_ALIVE" "$OSS_PID" "$EXT_CAFF"`

var sshIgnoredAssertionProcesses = map[string]bool{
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

func parseSSHPmsetAssertions(output string, ownPID int) (external bool, detail string) {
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
		pid, err := strconv.Atoi(strings.TrimSpace(line[4:openParen]))
		if err == nil && ownPID > 0 && pid == ownPID {
			continue
		}
		procName := strings.TrimSpace(line[openParen+1 : closeParen])
		if procName == "" {
			continue
		}
		lower := strings.ToLower(procName)
		if sshIgnoredAssertionProcesses[lower] {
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

func parseSSHVolumeLine(val string) (volumePct int32, muted bool) {
	volumePct = -1
	for _, part := range strings.Split(strings.TrimSpace(val), ",") {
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
				volumePct = int32(n)
			}
		case "output muted":
			muted = (v == "true")
		}
	}
	return volumePct, muted
}

func parseSSHDeviceStatusOutput(out []byte) DeviceControlResult {
	res := DeviceControlResult{
		BrightnessPct:   -1,
		VolumePct:       -1,
		CaffeinateState: "off",
		Transport:       "ssh",
	}

	raw := string(out)
	inPmset := false
	ossAlive := false
	extCaff := false

	for _, rawLine := range strings.Split(raw, "\n") {
		line := strings.TrimRight(rawLine, "\r")
		if line == "PMSET_BEGIN" {
			inPmset = true
			continue
		}
		if line == "PMSET_END" {
			inPmset = false
			continue
		}
		if inPmset {
			continue
		}
		switch {
		case strings.HasPrefix(line, "BRIGHT="):
			if n, err := strconv.Atoi(strings.TrimSpace(strings.TrimPrefix(line, "BRIGHT="))); err == nil && n >= 0 && n <= 100 {
				res.BrightnessPct = int32(n)
			}
		case strings.HasPrefix(line, "VOL="):
			res.VolumePct, res.Muted = parseSSHVolumeLine(strings.TrimPrefix(line, "VOL="))
		case strings.HasPrefix(line, "ASLEEP="):
			res.DisplayAsleep = strings.TrimSpace(strings.TrimPrefix(line, "ASLEEP=")) == "1"
		case strings.HasPrefix(line, "OSS_ALIVE="):
			ossAlive = strings.TrimSpace(strings.TrimPrefix(line, "OSS_ALIVE=")) == "1"
		case strings.HasPrefix(line, "EXT_CAFF="):
			extCaff = strings.TrimSpace(strings.TrimPrefix(line, "EXT_CAFF=")) == "1"
		}
	}

	// Only report "oss" or a real standalone external `caffeinate` (EXT_CAFF=1).
	// Ignore unrelated pmset assertions from always-on Mac apps (UURemote, AirPlayUIAgent, etc.).
	switch {
	case ossAlive:
		res.CaffeinateState = "oss"
		res.CaffeinateDetail = "OSS"
	case extCaff:
		res.CaffeinateState = "external"
		res.CaffeinateDetail = "caffeinate"
	}
	return res
}

func runDeviceControlSSH(ctx context.Context, target DeviceControlTarget, cmd string) ([]byte, string, int32, error) {
	if !target.hasSSH() {
		return nil, "", 0, errors.New("Mac SSH credentials are required when oss-relayd is unavailable")
	}
	t0 := time.Now()
	stdout, fp, err := runRemoteAppsSSHCommandWithTimeout(
		ctx,
		defaultDeviceControlSSHPool,
		target.Host,
		target.SSHPort,
		target.Username,
		target.Password,
		target.TrustedHostKey,
		cmd,
		nil,
		deviceControlSSHCommandTimeout,
	)
	rttMs := int32(time.Since(t0).Milliseconds())
	return stdout, fp, rttMs, err
}

//ffi:async
func DeviceControlGetStatus(ctx context.Context, target DeviceControlTarget) (DeviceControlResult, error) {
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action: relay.DeviceControlActionStatus,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	stdout, fp, rttMs, err := runDeviceControlSSH(ctx, target, sshDeviceStatusScript)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("relay (%v) and SSH (%w) both failed", relayErr, err)
		}
		return DeviceControlResult{}, err
	}
	res := parseSSHDeviceStatusOutput(stdout)
	res.RTTMillis = rttMs
	res.HostKeyFingerprint = fp
	return res, nil
}

//ffi:async
func DeviceControlSetBrightness(ctx context.Context, target DeviceControlTarget, value int32) (DeviceControlResult, error) {
	if value < 0 {
		value = 0
	} else if value > 100 {
		value = 100
	}
	v := int(value)
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action: relay.DeviceControlActionSetBrightness,
			Value:  &v,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	cmd := fmt.Sprintf(`for b in /opt/homebrew/bin/m1ddc /usr/local/bin/m1ddc; do
  if [ -x "$b" ]; then
    "$b" set luminance %d && exit 0
  fi
done
exit 45`, v)
	_, fp, rttMs, err := runDeviceControlSSH(ctx, target, cmd)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("brightness control requires oss-relayd or m1ddc (%v)", relayErr)
		}
		return DeviceControlResult{}, errors.New("brightness control requires oss-relayd or m1ddc")
	}
	return DeviceControlResult{
		BrightnessPct:      value,
		VolumePct:          -1,
		Transport:          "ssh",
		RTTMillis:          rttMs,
		HostKeyFingerprint: fp,
		Partial:            true,
	}, nil
}

//ffi:async
func DeviceControlSetVolume(ctx context.Context, target DeviceControlTarget, value int32) (DeviceControlResult, error) {
	if value < 0 {
		value = 0
	} else if value > 100 {
		value = 100
	}
	v := int(value)
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action: relay.DeviceControlActionSetVolume,
			Value:  &v,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	cmd := fmt.Sprintf(`/usr/bin/osascript -e 'set volume output volume %d'`, v)
	_, fp, rttMs, err := runDeviceControlSSH(ctx, target, cmd)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("relay (%v) and SSH (%w) both failed", relayErr, err)
		}
		return DeviceControlResult{}, err
	}
	return DeviceControlResult{
		BrightnessPct:      -1,
		VolumePct:          value,
		Transport:          "ssh",
		RTTMillis:          rttMs,
		HostKeyFingerprint: fp,
		Partial:            true,
	}, nil
}

//ffi:async
func DeviceControlSetMuted(ctx context.Context, target DeviceControlTarget, muted bool) (DeviceControlResult, error) {
	m := muted
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action: relay.DeviceControlActionSetVolume,
			Muted:  &m,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	cmd := fmt.Sprintf(`/usr/bin/osascript -e 'set volume output muted %t'`, muted)
	_, fp, rttMs, err := runDeviceControlSSH(ctx, target, cmd)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("relay (%v) and SSH (%w) both failed", relayErr, err)
		}
		return DeviceControlResult{}, err
	}
	return DeviceControlResult{
		BrightnessPct:      -1,
		VolumePct:          -1,
		Muted:              muted,
		Transport:          "ssh",
		RTTMillis:          rttMs,
		HostKeyFingerprint: fp,
		Partial:            true,
	}, nil
}

//ffi:async
func DeviceControlSetDisplayOn(ctx context.Context, target DeviceControlTarget, on bool) (DeviceControlResult, error) {
	onVal := on
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action: relay.DeviceControlActionSetDisplay,
			On:     &onVal,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	var cmd string
	if on {
		cmd = `/usr/bin/caffeinate -u -t 2`
	} else {
		cmd = `/usr/bin/pmset displaysleepnow`
	}
	_, fp, rttMs, err := runDeviceControlSSH(ctx, target, cmd)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("relay (%v) and SSH (%w) both failed", relayErr, err)
		}
		return DeviceControlResult{}, err
	}
	return DeviceControlResult{
		BrightnessPct:      -1,
		VolumePct:          -1,
		DisplayAsleep:      !on,
		Transport:          "ssh",
		RTTMillis:          rttMs,
		HostKeyFingerprint: fp,
		Partial:            true,
	}, nil
}

//ffi:async
func DeviceControlSetCaffeinate(ctx context.Context, target DeviceControlTarget, enabled bool) (DeviceControlResult, error) {
	en := enabled
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action:  relay.DeviceControlActionSetCaffeinate,
			Enabled: &en,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	var cmd string
	if enabled {
		cmd = sshCheckOSSAliveSnippet + `
if [ "$OSS_ALIVE" != "1" ]; then
  nohup /usr/bin/caffeinate -dimsu >/dev/null 2>&1 </dev/null &
  echo $! > ` + deviceControlSSHCaffeinatePIDFile + `
fi
` + sshDeviceCaffeinateStatusScript
	} else {
		cmd = `STOPPED_PIDS=""
` + sshCheckOSSAliveSnippet + `
if [ -f ` + deviceControlSSHCaffeinatePIDFile + ` ]; then
  if [ "$OSS_ALIVE" = "1" ]; then
    kill "$OSS_PID" 2>/dev/null || true
    STOPPED_PIDS="$OSS_PID"
  fi
  rm -f ` + deviceControlSSHCaffeinatePIDFile + `
fi
if [ -z "$STOPPED_PIDS" ]; then
  while read -r pid argv0 rest; do
    [ -z "$pid" ] && continue
    if [ "$(/usr/bin/basename "$argv0" 2>/dev/null)" = "caffeinate" ]; then
      HAS_W=0
      SKIP_NEXT=0
      for tok in $rest; do
        if [ "$SKIP_NEXT" = "1" ]; then SKIP_NEXT=0; continue; fi
        case "$tok" in
          --) break ;;
          -t) SKIP_NEXT=1 ;;
          -*)
            case "$tok" in
              -*w*) HAS_W=1; break ;;
            esac
            ;;
          *) break ;;
        esac
      done
      if [ "$HAS_W" = "0" ]; then
        kill "$pid" 2>/dev/null || true
        STOPPED_PIDS="$STOPPED_PIDS $pid"
      fi
    fi
  done <<EOF_KILL
$(/bin/ps -axo pid=,args= 2>/dev/null || true)
EOF_KILL
fi
i=0
while [ -n "$STOPPED_PIDS" ] && [ "$i" -lt 12 ]; do
  STILL_ALIVE=""
  for p in $STOPPED_PIDS; do
    if kill -0 "$p" 2>/dev/null; then STILL_ALIVE="$STILL_ALIVE $p"; fi
  done
  STOPPED_PIDS="$STILL_ALIVE"
  [ -z "$STOPPED_PIDS" ] && break
  sleep 0.025
  i=$((i + 1))
done
` + sshDeviceCaffeinateStatusScript
	}

	stdout, fp, rttMs, err := runDeviceControlSSH(ctx, target, cmd)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("relay (%v) and SSH (%w) both failed", relayErr, err)
		}
		return DeviceControlResult{}, err
	}
	res := parseSSHDeviceStatusOutput(stdout)
	res.BrightnessPct = -1
	res.VolumePct = -1
	res.RTTMillis = rttMs
	res.HostKeyFingerprint = fp
	res.Partial = true
	return res, nil
}

//ffi:async
func DeviceControlRestart(ctx context.Context, target DeviceControlTarget) (DeviceControlResult, error) {
	var relayErr error
	if target.hasRelay() {
		res, err := tryRelayDeviceControl(ctx, target, relay.DeviceControlRequest{
			Action: relay.DeviceControlActionRestart,
		})
		if err == nil {
			return res, nil
		}
		relayErr = err
		if !target.hasSSH() {
			return DeviceControlResult{}, relayErr
		}
	}

	// Graceful macOS GUI restart (never shutdown/halt).
	cmd := `nohup /bin/sh -c 'sleep 0.2; /usr/bin/osascript -e "tell application \"System Events\" to restart"' >/dev/null 2>&1 </dev/null &`
	_, fp, rttMs, err := runDeviceControlSSH(ctx, target, cmd)
	if err != nil {
		if relayErr != nil {
			return DeviceControlResult{}, fmt.Errorf("relay (%v) and SSH (%w) both failed", relayErr, err)
		}
		return DeviceControlResult{}, err
	}
	return DeviceControlResult{
		BrightnessPct:      -1,
		VolumePct:          -1,
		Transport:          "ssh",
		RTTMillis:          rttMs,
		HostKeyFingerprint: fp,
		Partial:            true,
	}, nil
}
