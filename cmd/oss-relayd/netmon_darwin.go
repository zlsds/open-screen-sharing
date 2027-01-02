//go:build darwin

package main

import (
	"errors"
	"log"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

type networkMonitor interface {
	Close() error
}

type systemPowerMonitor interface {
	Stop()
}

type darwinNetworkMonitor struct {
	routeFD   int
	wakePipe  [2]int
	powerPipe [2]int
	powerMon  systemPowerMonitor

	debounce time.Duration
	onChange func()
	logger   *log.Logger

	closeOnce sync.Once
	wg        sync.WaitGroup
}

func startNetworkMonitor(debounce time.Duration, onChange func(), logger *log.Logger) networkMonitor {
	if debounce <= 0 {
		debounce = 200 * time.Millisecond
	}
	if onChange == nil {
		return nil
	}

	routeFD, err := syscall.Socket(syscall.AF_ROUTE, syscall.SOCK_RAW, 0)
	if err != nil {
		if logger != nil {
			logger.Printf("netmon: AF_ROUTE socket failed (%v); falling back to EADDRNOTAVAIL refresh", err)
		}
		return nil
	}
	syscall.CloseOnExec(routeFD)
	if err := syscall.SetNonblock(routeFD, true); err != nil {
		_ = syscall.Close(routeFD)
		return nil
	}

	var wakePipe [2]int
	if err := syscall.Pipe(wakePipe[:]); err != nil {
		_ = syscall.Close(routeFD)
		return nil
	}
	for _, fd := range wakePipe {
		syscall.CloseOnExec(fd)
		_ = syscall.SetNonblock(fd, true)
	}

	var powerPipe [2]int
	if err := syscall.Pipe(powerPipe[:]); err != nil {
		_ = syscall.Close(wakePipe[0])
		_ = syscall.Close(wakePipe[1])
		_ = syscall.Close(routeFD)
		return nil
	}
	for _, fd := range powerPipe {
		syscall.CloseOnExec(fd)
		_ = syscall.SetNonblock(fd, true)
	}

	m := &darwinNetworkMonitor{
		routeFD:   routeFD,
		wakePipe:  wakePipe,
		powerPipe: powerPipe,
		powerMon:  startSystemPowerMonitor(powerPipe[1]),
		debounce:  debounce,
		onChange:  onChange,
		logger:    logger,
	}

	m.wg.Add(1)
	go m.pollLoop()
	return m
}

func isRelevantRouteMessage(msg []byte) bool {
	if len(msg) < 4 {
		return false
	}
	// BSD rt_msghdr / if_msghdr / ifa_msghdr share the same 4-byte prefix:
	// [0..1] msglen, [2] version, [3] type.
	switch msg[3] {
	case unix.RTM_NEWADDR,
		unix.RTM_DELADDR,
		unix.RTM_IFINFO,
		unix.RTM_ADD,
		unix.RTM_DELETE,
		unix.RTM_CHANGE,
		unix.RTM_NEWMADDR,
		unix.RTM_DELMADDR:
		return true
	default:
		return false
	}
}

func (m *darwinNetworkMonitor) pollLoop() {
	defer m.wg.Done()

	fds := []unix.PollFd{
		{Fd: int32(m.routeFD), Events: unix.POLLIN},
		{Fd: int32(m.wakePipe[0]), Events: unix.POLLIN},
		{Fd: int32(m.powerPipe[0]), Events: unix.POLLIN},
	}

	var (
		buf       [2048]byte
		pendingAt time.Time
	)

	for {
		timeoutMs := -1
		if !pendingAt.IsZero() {
			rem := time.Until(pendingAt)
			if rem <= 0 {
				pendingAt = time.Time{}
				m.onChange()
				continue
			}
			timeoutMs = int(rem.Milliseconds())
			if timeoutMs < 1 {
				timeoutMs = 1
			}
		}

		fds[0].Revents = 0
		fds[1].Revents = 0
		fds[2].Revents = 0

		_, err := unix.Poll(fds, timeoutMs)
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return
		}

		// Shutdown wakeup pipe signalled.
		if fds[1].Revents != 0 {
			return
		}

		triggered := false
		if fds[0].Revents&(unix.POLLERR|unix.POLLHUP|unix.POLLNVAL) != 0 {
			return
		}
		if fds[0].Revents&unix.POLLIN != 0 {
			for {
				n, rerr := syscall.Read(m.routeFD, buf[:])
				if n > 0 && isRelevantRouteMessage(buf[:n]) {
					triggered = true
				}
				if rerr != nil {
					if errors.Is(rerr, syscall.EAGAIN) || errors.Is(rerr, syscall.EWOULDBLOCK) {
						break
					}
					if errors.Is(rerr, syscall.EINTR) {
						continue
					}
					return
				}
				if n == 0 {
					break
				}
			}
		}

		if fds[2].Revents&unix.POLLIN != 0 {
			for {
				n, rerr := syscall.Read(m.powerPipe[0], buf[:])
				if n > 0 {
					triggered = true
				}
				if rerr != nil {
					if errors.Is(rerr, syscall.EAGAIN) || errors.Is(rerr, syscall.EWOULDBLOCK) {
						break
					}
					if errors.Is(rerr, syscall.EINTR) {
						continue
					}
					break
				}
				if n == 0 {
					break
				}
			}
		}

		if triggered {
			pendingAt = time.Now().Add(m.debounce)
		}
		if !pendingAt.IsZero() && !time.Now().Before(pendingAt) {
			pendingAt = time.Time{}
			m.onChange()
		}
	}
}

// notifyPowerEvent writes one byte into the power notification pipe (used by tests).
func (m *darwinNetworkMonitor) notifyPowerEvent() {
	if m == nil {
		return
	}
	_, _ = syscall.Write(m.powerPipe[1], []byte{'W'})
}

func (m *darwinNetworkMonitor) Close() error {
	if m == nil {
		return nil
	}
	m.closeOnce.Do(func() {
		if m.powerMon != nil {
			m.powerMon.Stop()
		}
		_, _ = syscall.Write(m.wakePipe[1], []byte{'X'})
		_ = syscall.Close(m.wakePipe[1])
		m.wg.Wait()
		_ = syscall.Close(m.routeFD)
		_ = syscall.Close(m.wakePipe[0])
		_ = syscall.Close(m.powerPipe[0])
		_ = syscall.Close(m.powerPipe[1])
	})
	return nil
}
