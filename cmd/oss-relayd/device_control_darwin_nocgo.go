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
	caffeinateCmd *exec.Cmd
	caffeinatePID int
}

func (dc *DeviceController) closeLocked() error {
	dc.stopManagedCaffeinateLocked()
	return nil
}

func (dc *DeviceController) stopManagedCaffeinateLocked() {
	if dc.plat.caffeinateCmd != nil && dc.plat.caffeinateCmd.Process != nil {
		_ = dc.plat.caffeinateCmd.Process.Signal(syscall.SIGTERM)
		go func(cmd *exec.Cmd) { _ = cmd.Wait() }(dc.plat.caffeinateCmd)
	}
	dc.plat.caffeinateCmd = nil
	dc.plat.caffeinatePID = 0
}

func (dc *DeviceController) isManagedCaffeinateAliveLocked() bool {
	if dc.plat.caffeinatePID <= 0 {
		return false
	}
	proc, err := os.FindProcess(dc.plat.caffeinatePID)
	if err != nil {
		dc.plat.caffeinateCmd = nil
		dc.plat.caffeinatePID = 0
		return false
	}
	if err := proc.Signal(syscall.Signal(0)); err != nil {
		dc.plat.caffeinateCmd = nil
		dc.plat.caffeinatePID = 0
		return false
	}
	return true
}

func (dc *DeviceController) readStatusLocked(ctx context.Context) (relay.DeviceControlStatus, error) {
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

	if dc.isManagedCaffeinateAliveLocked() {
		st.CaffeinateState = "oss"
		st.CaffeinateDetail = "OSS Relay"
	} else if ext, detail := detectExternalCaffeinate(ctx, os.Getpid()); ext {
		st.CaffeinateState = "external"
		st.CaffeinateDetail = detail
	}

	return st, nil
}

func (dc *DeviceController) setBrightnessLocked(ctx context.Context, pct int) error {
	return setM1DDCBrightness(ctx, pct)
}

func (dc *DeviceController) setVolumeLocked(ctx context.Context, value *int, muted *bool) error {
	return osascriptSetVolume(ctx, value, muted)
}

func (dc *DeviceController) setDisplayLocked(ctx context.Context, on bool) error {
	if !on {
		_, err := runCommandTimeout(ctx, 2*time.Second, "/usr/bin/pmset", "displaysleepnow")
		return err
	}
	_, err := runCommandTimeout(ctx, 3*time.Second, "/usr/bin/caffeinate", "-u", "-t", "2")
	return err
}

func (dc *DeviceController) setCaffeinateLocked(ctx context.Context, enabled bool) error {
	if enabled {
		if dc.isManagedCaffeinateAliveLocked() {
			return nil
		}
		cmd := exec.Command("/usr/bin/caffeinate", "-dimsu")
		if err := cmd.Start(); err != nil {
			return err
		}
		dc.plat.caffeinateCmd = cmd
		dc.plat.caffeinatePID = cmd.Process.Pid
		return nil
	}

	if dc.isManagedCaffeinateAliveLocked() {
		dc.stopManagedCaffeinateLocked()
		return nil
	}

	stopStandaloneExternalCaffeinate(ctx, os.Getpid())
	return nil
}

func (dc *DeviceController) scheduleRestartLocked() error {
	logger := dc.logger
	time.AfterFunc(150*time.Millisecond, func() {
		performMacRestart(logger)
	})
	return nil
}
