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

func (dc *DeviceController) readStatus(_ context.Context) (relay.DeviceControlStatus, error) {
	return relay.DeviceControlStatus{
		BrightnessPct:   -1,
		VolumePct:       -1,
		CaffeinateState: "off",
		Transport:       "relay",
	}, errDeviceControlUnsupported
}

func (dc *DeviceController) setBrightness(_ context.Context, _ int) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) setVolume(_ context.Context, _ *int, _ *bool) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) setDisplay(_ context.Context, _ bool) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) setCaffeinate(_ context.Context, _ bool) error {
	return errDeviceControlUnsupported
}

func (dc *DeviceController) scheduleRestart() error {
	return errDeviceControlUnsupported
}

func snapshotDisplayTopology() DisplayTopologySnapshot {
	return DisplayTopologySnapshot{Supported: false}
}
