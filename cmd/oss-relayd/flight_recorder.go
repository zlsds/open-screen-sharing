package main

import (
	"fmt"
	"log"
	"os"
	"path/filepath"
	"runtime/trace"
	"sync"
	"time"
)

const (
	defaultFlightMinAge       = 10 * time.Second
	defaultFlightMaxBytes     = 8 << 20
	defaultFlightDumpDir      = "/var/log/oss-relay"
	defaultFlightDumpCooldown = 30 * time.Second
)

// flightRecorderManager wraps Go's native runtime/trace.FlightRecorder with
// cooldown-protected black-box snapshot dumps that degrade silently on write failure.
type flightRecorderManager struct {
	mu       sync.Mutex
	fr       *trace.FlightRecorder
	dumpDir  string
	cooldown time.Duration
	lastDump time.Time
	logger   *log.Logger
	closed   bool
}

func newFlightRecorderManager(dumpDir string, cooldown time.Duration, logger *log.Logger) *flightRecorderManager {
	if dumpDir == "" {
		dumpDir = defaultFlightDumpDir
	}
	if cooldown < 0 {
		cooldown = 0
	}
	m := &flightRecorderManager{
		dumpDir:  dumpDir,
		cooldown: cooldown,
		logger:   logger,
	}
	fr := trace.NewFlightRecorder(trace.FlightRecorderConfig{
		MinAge:   defaultFlightMinAge,
		MaxBytes: defaultFlightMaxBytes,
	})
	if err := fr.Start(); err != nil {
		if logger != nil {
			logger.Printf("flight recorder disabled (start failed): %v", err)
		}
		return m
	}
	m.fr = fr
	return m
}

// Dump writes the most recent 10s flight trace to <dumpDir>/flight-<ts>.trace.
// Returns ("", nil) if disabled or within cooldown. Any I/O error is logged and
// returned without crashing the daemon.
func (m *flightRecorderManager) Dump(reason string) (string, error) {
	if m == nil {
		return "", nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.fr == nil || !m.fr.Enabled() {
		return "", nil
	}
	now := time.Now()
	if m.cooldown > 0 && !m.lastDump.IsZero() && now.Sub(m.lastDump) < m.cooldown {
		return "", nil
	}
	if err := os.MkdirAll(m.dumpDir, 0o755); err != nil {
		return "", err
	}
	name := fmt.Sprintf("flight-%s.trace", now.UTC().Format("20060102-150405.000"))
	path := filepath.Join(m.dumpDir, name)
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return "", err
	}
	_, writeErr := m.fr.WriteTo(f)
	closeErr := f.Close()
	if writeErr != nil {
		_ = os.Remove(path)
		return "", writeErr
	}
	if closeErr != nil {
		_ = os.Remove(path)
		return "", closeErr
	}
	m.lastDump = now
	return path, nil
}

// Close stops the underlying FlightRecorder cleanly.
func (m *flightRecorderManager) Close() {
	if m == nil {
		return
	}
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return
	}
	m.closed = true
	fr := m.fr
	m.fr = nil
	m.mu.Unlock()
	if fr != nil {
		fr.Stop()
	}
}
