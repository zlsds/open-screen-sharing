//go:build !darwin

package main

import (
	"context"
	"net"
	"syscall"
)

const (
	videoSocketBufBytes = 4 << 20
	audioSocketBufBytes = 512 << 10
)

func listenOuterUDP(listenAddr string, audio bool) (*net.UDPConn, error) {
	lc := net.ListenConfig{}
	pc, err := lc.ListenPacket(context.Background(), "udp", listenAddr)
	if err != nil {
		return nil, err
	}
	uconn := pc.(*net.UDPConn)
	bufBytes := videoSocketBufBytes
	if audio {
		bufBytes = audioSocketBufBytes
	}
	setSocketBuffersBestEffort(uconn, bufBytes)
	return uconn, nil
}

func listenLocalLegUDP(bindAddr string, audio bool) (*net.UDPConn, error) {
	lc := net.ListenConfig{
		Control: func(network, address string, c syscall.RawConn) error {
			return nil
		},
	}
	pc, err := lc.ListenPacket(context.Background(), "udp4", bindAddr)
	if err != nil {
		return nil, err
	}
	uconn := pc.(*net.UDPConn)
	bufBytes := videoSocketBufBytes
	if audio {
		bufBytes = audioSocketBufBytes
	}
	setSocketBuffersBestEffort(uconn, bufBytes)
	return uconn, nil
}

func verifySocketQoS(audio bool) error {
	return nil
}

func setSocketBuffersBestEffort(conn *net.UDPConn, target int) {
	for size := target; size >= 64<<10; size /= 2 {
		if err := conn.SetReadBuffer(size); err == nil {
			break
		}
	}
	for size := target; size >= 64<<10; size /= 2 {
		if err := conn.SetWriteBuffer(size); err == nil {
			break
		}
	}
}
