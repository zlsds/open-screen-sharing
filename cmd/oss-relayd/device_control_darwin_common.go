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
	"path/filepath"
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

func hasConsoleGUIUser() bool {
	_, ok := consoleUserUID()
	return ok
}

var hasConsoleGUIUserFn = hasConsoleGUIUser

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
	if hasConsoleGUIUserFn() {
		if out, err := runOsascript(ctx, 1500*time.Millisecond, "-l", "JavaScript", "-e", `ObjC.import("CoreGraphics"); Boolean($.CGDisplayIsAsleep($.CGMainDisplayID()))`); err == nil {
			return strings.EqualFold(strings.TrimSpace(string(out)), "true")
		}
	}
	return false
}

// isStandaloneCaffeinateArgs reports whether argv[1:] of a `caffeinate` process
// represents a standalone invocation (NOT bound to another PID via `-w`).
func isStandaloneCaffeinateArgs(args []string) bool {
	skipNext := false
	for _, tok := range args {
		if skipNext {
			skipNext = false
			continue
		}
		if tok == "--" {
			break
		}
		if tok == "-t" {
			skipNext = true
			continue
		}
		if !strings.HasPrefix(tok, "-") || tok == "-" {
			break
		}
		if strings.ContainsRune(tok[1:], 'w') {
			return false
		}
	}
	return true
}

// parseKernProcArgs2 parses the raw byte buffer returned by macOS
// sysctl(CTL_KERN, KERN_PROCARGS2, pid) into argv strings.
func parseKernProcArgs2(raw []byte) ([]string, bool) {
	if len(raw) < 4 {
		return nil, false
	}
	argc := int(int32(raw[0]) | int32(raw[1])<<8 | int32(raw[2])<<16 | int32(raw[3])<<24)
	if argc <= 0 || argc > 1024 {
		return nil, false
	}
	// Skip exec_path (NUL-terminated) and trailing NUL padding bytes.
	i := 4
	for i < len(raw) && raw[i] != 0 {
		i++
	}
	for i < len(raw) && raw[i] == 0 {
		i++
	}
	if i >= len(raw) {
		return nil, false
	}
	args := make([]string, 0, argc)
	for len(args) < argc && i < len(raw) {
		start := i
		for i < len(raw) && raw[i] != 0 {
			i++
		}
		args = append(args, string(raw[start:i]))
		i++ // skip NUL separator
	}
	return args, len(args) > 0
}

// parseExternalCaffeinatePIDs parses `ps -axo pid=,args=` output (avoiding BSD
// ps's 16-char `comm=` truncation) excluding ownPID.
// standalonePIDs contains standalone `caffeinate` processes that are NOT bound
// to another PID via `-w`.
func parseExternalCaffeinatePIDs(output string, ownPID int) (allPIDs []int, standalonePIDs []int) {
	for _, line := range strings.Split(output, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		pid, err := strconv.Atoi(fields[0])
		if err != nil || pid <= 0 || pid == ownPID {
			continue
		}
		if filepath.Base(fields[1]) != "caffeinate" {
			continue
		}
		allPIDs = append(allPIDs, pid)
		if isStandaloneCaffeinateArgs(fields[2:]) {
			standalonePIDs = append(standalonePIDs, pid)
		}
	}
	return allPIDs, standalonePIDs
}

func findExternalCaffeinatePIDsShell(ctx context.Context, ownPID int) (allPIDs []int, standalonePIDs []int) {
	out, err := runCommandTimeout(ctx, 1500*time.Millisecond, "/bin/ps", "-axo", "pid=,args=")
	if err != nil {
		return nil, nil
	}
	return parseExternalCaffeinatePIDs(string(out), ownPID)
}

func findExternalCaffeinatePIDs(ctx context.Context, ownPID int) (allPIDs []int, standalonePIDs []int) {
	return findExternalCaffeinatePIDsPlatform(ctx, ownPID)
}

func detectExternalCaffeinate(ctx context.Context, ownPID int) (active bool, detail string) {
	// Only report real standalone external `caffeinate` processes (without `-w`).
	// Do NOT fall back to `pmset -g assertions`, which unrelated always-on apps
	// (UURemote, AirPlayUIAgent, `caffeinate -i -w <pid>`) hold 24/7 and would
	// trap the Caffeinate toggle in "Active (Mac)".
	if _, standalonePIDs := findExternalCaffeinatePIDs(ctx, ownPID); len(standalonePIDs) > 0 {
		return true, "caffeinate"
	}
	return false, ""
}

func stopStandaloneExternalCaffeinate(ctx context.Context, ownPID int) {
	_, standalone := findExternalCaffeinatePIDs(ctx, ownPID)
	if len(standalone) == 0 {
		return
	}
	alive := make([]int, 0, len(standalone))
	for _, pid := range standalone {
		if proc, err := os.FindProcess(pid); err == nil {
			if err := proc.Signal(syscall.SIGTERM); err == nil {
				alive = append(alive, pid)
			}
		}
	}
	// Wait up to 300ms (polling every 25ms) so the subsequent status read
	// immediately reflects "off" instead of stale "external".
	deadline := time.Now().Add(300 * time.Millisecond)
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for len(alive) > 0 && time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		remaining := alive[:0]
		for _, pid := range alive {
			proc, err := os.FindProcess(pid)
			if err != nil {
				continue
			}
			if err := proc.Signal(syscall.Signal(0)); err == nil {
				remaining = append(remaining, pid)
			}
		}
		alive = remaining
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
