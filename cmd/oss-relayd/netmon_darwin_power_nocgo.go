//go:build darwin && !cgo

package main

func startSystemPowerMonitor(_ int) systemPowerMonitor {
	return nil
}
