//go:build darwin && !cgo

package main

import (
	"context"
	"os"
	"os/exec"
	"syscall"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

type platformDeviceControl struct {
	caffeinateCmd  *exec.Cmd
	caffeinatePID  int
	caffeinateDone chan struct{}
}

func (dc *DeviceController) closeLocked() error {
	dc.stopManagedCaffeinateLocked()
	return nil
}

func (dc *DeviceController) stopManagedCaffeinateLocked() {
	if dc.plat.caffeinateCmd != nil && dc.plat.caffeinateCmd.Process != nil {
		_ = dc.plat.caffeinateCmd.Process.Signal(syscall.SIGTERM)
	}
	dc.plat.caffeinateCmd = nil
	dc.plat.caffeinatePID = 0
	dc.plat.caffeinateDone = nil
}

func (dc *DeviceController) isManagedCaffeinateAliveLocked() bool {
	if dc.plat.caffeinatePID <= 0 || dc.plat.caffeinateDone == nil {
		return false
	}
	select {
	case <-dc.plat.caffeinateDone:
		dc.plat.caffeinateCmd = nil
		dc.plat.caffeinatePID = 0
		dc.plat.caffeinateDone = nil
		return false
	default:
		return true
	}
}

func findExternalCaffeinatePIDsPlatform(ctx context.Context, ownPID int) (allPIDs []int, standalonePIDs []int) {
	return findExternalCaffeinatePIDsShell(ctx, ownPID)
}

func (dc *DeviceController) readStatus(ctx context.Context) (relay.DeviceControlStatus, error) {
	st := relay.DeviceControlStatus{
		BrightnessPct:   -1,
		VolumePct:       -1,
		CaffeinateState: "off",
		Transport:       "relay",
	}

	if pct, ok := getM1DDCBrightness(ctx); ok {
		st.BrightnessPct = pct
	}
	if vol, muted, ok := osascriptGetVolume(ctx); ok {
		st.VolumePct = vol
		st.Muted = muted
	}
	st.DisplayAsleep = shellDetectDisplayAsleep(ctx)

	dc.mu.Lock()
	ossActive := dc.isManagedCaffeinateAliveLocked()
	dc.mu.Unlock()

	if ossActive {
		st.CaffeinateState = "oss"
		st.CaffeinateDetail = "OSS Relay"
	} else if ext, detail := detectExternalCaffeinate(ctx, os.Getpid()); ext {
		st.CaffeinateState = "external"
		st.CaffeinateDetail = detail
	}

	return st, nil
}

func (dc *DeviceController) setBrightness(ctx context.Context, pct int) error {
	return setM1DDCBrightness(ctx, pct)
}

func (dc *DeviceController) setVolume(ctx context.Context, value *int, muted *bool) error {
	return osascriptSetVolume(ctx, value, muted)
}

func (dc *DeviceController) setDisplay(ctx context.Context, on bool) error {
	if !on {
		_, err := runCommandTimeout(ctx, 2*time.Second, "/usr/bin/pmset", "displaysleepnow")
		return err
	}
	_, err := runCommandTimeout(ctx, 3*time.Second, "/usr/bin/caffeinate", "-u", "-t", "2")
	return err
}

func (dc *DeviceController) setCaffeinate(ctx context.Context, enabled bool) error {
	dc.mu.Lock()
	if enabled {
		if dc.isManagedCaffeinateAliveLocked() {
			dc.mu.Unlock()
			return nil
		}
		cmd := exec.Command("/usr/bin/caffeinate", "-dimsu")
		if err := cmd.Start(); err != nil {
			dc.mu.Unlock()
			return err
		}
		done := make(chan struct{})
		go func(c *exec.Cmd, ch chan struct{}) {
			_ = c.Wait()
			close(ch)
		}(cmd, done)
		dc.plat.caffeinateCmd = cmd
		dc.plat.caffeinatePID = cmd.Process.Pid
		dc.plat.caffeinateDone = done
		dc.mu.Unlock()
		return nil
	}

	if dc.isManagedCaffeinateAliveLocked() {
		dc.stopManagedCaffeinateLocked()
		dc.mu.Unlock()
		return nil
	}
	dc.mu.Unlock()

	stopStandaloneExternalCaffeinate(ctx, os.Getpid())
	return nil
}

func (dc *DeviceController) scheduleRestart() error {
	logger := dc.logger
	time.AfterFunc(150*time.Millisecond, func() {
		performMacRestart(logger)
	})
	return nil
}

func snapshotDisplayTopology() DisplayTopologySnapshot {
	return DisplayTopologySnapshot{Supported: false}
}
