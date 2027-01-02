//go:build !unix

package main

import "os"

func registerFlightDumpSignal(_ chan<- os.Signal) {}
