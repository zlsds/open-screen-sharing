//go:build unix

package main

import (
	"os"
	"os/signal"
	"syscall"
)

func registerFlightDumpSignal(ch chan<- os.Signal) {
	signal.Notify(ch, syscall.SIGUSR1)
}
