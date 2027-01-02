//go:build !darwin

package main

import (
	"context"
	"errors"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

var errDeviceControlUnsupported = errors.New("device control is only supported on macOS")

type platformDeviceControl struct{}

func (dc *DeviceController) closeLocked() error { return nil }

func (dc *DeviceController) readStatusLocked(_ context.Context) (relay.DeviceControlStatus, error) {
	return relay.DeviceControlStatus{
		BrightnessPct:   -1,
		VolumePct:       -1,
		CaffeinateState: "off",
		Transport:       "relay",
	}, errDeviceControlUnsupported
}

func (dc *DeviceController) setBrightnessLocked(_ context.Context, _ int) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) setVolumeLocked(_ context.Context, _ *int, _ *bool) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) setDisplayLocked(_ context.Context, _ bool) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) setCaffeinateLocked(_ context.Context, _ bool) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) scheduleRestartLocked() error {
	return errDeviceControlUnsupported
}

func snapshotDisplayTopology() DisplayTopologySnapshot {
	return DisplayTopologySnapshot{Supported: false}
}
