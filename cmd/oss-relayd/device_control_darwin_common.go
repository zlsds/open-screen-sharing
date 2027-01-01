//go:build darwin

package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func runCommandTimeout(ctx context.Context, timeout time.Duration, name string, args ...string) ([]byte, error) {
	cctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(cctx, name, args...)
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &bytes.Buffer{}
	err := cmd.Run()
	return out.Bytes(), err
}

func findM1DDC() string {
	for _, candidate := range []string{"/opt/homebrew/bin/m1ddc", "/usr/local/bin/m1ddc"} {
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() {
			return candidate
		}
	}
	if p, err := exec.LookPath("m1ddc"); err == nil {
		return p
	}
	return ""
}

func getM1DDCBrightness(ctx context.Context) (int, bool) {
	bin := findM1DDC()
	if bin == "" {
		return -1, false
	}
	out, err := runCommandTimeout(ctx, 1500*time.Millisecond, bin, "get", "luminance")
	if err != nil {
		return -1, false
	}
	v, err := strconv.Atoi(strings.TrimSpace(string(out)))
	if err != nil || v < 0 || v > 100 {
		return -1, false
	}
	return v, true
}

func setM1DDCBrightness(ctx context.Context, pct int) error {
	bin := findM1DDC()
	if bin == "" {
		return errors.New("brightness control unavailable on this display")
	}
	_, err := runCommandTimeout(ctx, 1500*time.Millisecond, bin, "set", "luminance", strconv.Itoa(pct))
	return err
}

func consoleUserUID() (int, bool) {
	info, err := os.Stat("/dev/console")
	if err != nil {
		return 0, false
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || st.Uid == 0 {
		return 0, false
	}
	return int(st.Uid), true
}

func runOsascript(ctx context.Context, timeout time.Duration, args ...string) ([]byte, error) {
	if os.Geteuid() == 0 {
		if uid, ok := consoleUserUID(); ok {
			fullArgs := append([]string{"asuser", strconv.Itoa(uid), "/usr/bin/osascript"}, args...)
			if out, err := runCommandTimeout(ctx, timeout, "/bin/launchctl", fullArgs...); err == nil {
				return out, nil
			}
		}
	}
	return runCommandTimeout(ctx, timeout, "/usr/bin/osascript", args...)
}

func osascriptGetVolume(ctx context.Context) (int, bool, bool) {
	out, err := runOsascript(ctx, 2*time.Second, "-e", "get volume settings")
	if err != nil {
		return -1, false, false
	}
	return parseVolumeSettings(string(out))
}

func osascriptSetVolume(ctx context.Context, value *int, muted *bool) error {
	var script string
	switch {
	case value != nil && muted != nil:
		script = fmt.Sprintf("set volume output volume %d output muted %t", *value, *muted)
	case value != nil:
		script = fmt.Sprintf("set volume output volume %d", *value)
	case muted != nil:
		script = fmt.Sprintf("set volume output muted %t", *muted)
	default:
		return nil
	}
	_, err := runOsascript(ctx, 2*time.Second, "-e", script)
	return err
}

func shellDetectDisplayAsleep(ctx context.Context) bool {
	if out, err := runCommandTimeout(ctx, 1200*time.Millisecond, "/usr/sbin/ioreg", "-r", "-c", "IOMobileFramebufferShim", "-d", "1"); err == nil {
		if asleep, ok := parseIoregDisplayPowerState(string(out), true); ok {
			return asleep
		}
	}
	if out, err := runCommandTimeout(ctx, 1200*time.Millisecond, "/usr/sbin/ioreg", "-n", "IODisplayWrangler", "-r"); err == nil {
		if asleep, ok := parseIoregDisplayPowerState(string(out), false); ok {
			return asleep
		}
	}
	if out, err := runOsascript(ctx, 1500*time.Millisecond, "-l", "JavaScript", "-e", `ObjC.import("CoreGraphics"); Boolean($.CGDisplayIsAsleep($.CGMainDisplayID()))`); err == nil {
		return strings.EqualFold(strings.TrimSpace(string(out)), "true")
	}
	return false
}

// findExternalCaffeinatePIDs scans running `caffeinate` processes excluding ownPID.
// standalonePIDs contains manual `caffeinate` processes that are NOT watching a
// specific PID via `-w`.
func findExternalCaffeinatePIDs(ctx context.Context, ownPID int) (allPIDs []int, standalonePIDs []int) {
	out, err := runCommandTimeout(ctx, 1500*time.Millisecond, "/bin/ps", "-axo", "pid=,comm=,args=")
	if err != nil {
		return nil, nil
	}
	for _, line := range strings.Split(string(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		pid, err := strconv.Atoi(fields[0])
		if err != nil || pid <= 0 || pid == ownPID {
			continue
		}
		comm := fields[1]
		if comm != "caffeinate" && !strings.HasSuffix(comm, "/caffeinate") {
			continue
		}
		allPIDs = append(allPIDs, pid)
		hasWaitFlag := false
		for _, tok := range fields[2:] {
			if tok == "-w" || (strings.HasPrefix(tok, "-w") && len(tok) > 2) {
				hasWaitFlag = true
				break
			}
		}
		if !hasWaitFlag {
			standalonePIDs = append(standalonePIDs, pid)
		}
	}
	return allPIDs, standalonePIDs
}

func detectExternalCaffeinate(ctx context.Context, ownPID int) (active bool, detail string) {
	if allPIDs, _ := findExternalCaffeinatePIDs(ctx, ownPID); len(allPIDs) > 0 {
		return true, "caffeinate"
	}
	out, err := runCommandTimeout(ctx, 1500*time.Millisecond, "/usr/bin/pmset", "-g", "assertions")
	if err != nil {
		return false, ""
	}
	return parsePmsetAssertions(string(out), ownPID)
}

func stopStandaloneExternalCaffeinate(ctx context.Context, ownPID int) {
	_, standalone := findExternalCaffeinatePIDs(ctx, ownPID)
	for _, pid := range standalone {
		if proc, err := os.FindProcess(pid); err == nil {
			_ = proc.Signal(syscall.SIGTERM)
		}
	}
}

func performMacRestart(logger *log.Logger) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Try graceful GUI restart first so active apps close cleanly.
	if _, err := runOsascript(ctx, 4*time.Second, "-e", `tell application "System Events" to restart`); err == nil {
		return
	} else if logger != nil {
		logger.Printf("device_control: System Events restart failed (%v), checking root fallback", err)
	}

	// When running as a root LaunchDaemon (e.g. Lock Screen / LoginWindow),
	// fallback to `/sbin/shutdown -r now` (RESTART only, never halt/poweroff).
	if os.Geteuid() == 0 {
		if _, err := runCommandTimeout(ctx, 4*time.Second, "/sbin/shutdown", "-r", "now"); err != nil && logger != nil {
			logger.Printf("device_control: shutdown -r now failed: %v", err)
		}
	}
}
