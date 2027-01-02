//go:build !darwin

package main

import (
	"log"
	"time"
)

type networkMonitor interface {
	Close() error
}

type noopNetworkMonitor struct{}

func (noopNetworkMonitor) Close() error { return nil }

func startNetworkMonitor(_ time.Duration, _ func(), _ *log.Logger) networkMonitor {
	return noopNetworkMonitor{}
}
