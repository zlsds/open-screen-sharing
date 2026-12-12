//go:build !darwin

package rdp

func configureTCPSocket(fd uintptr) {}
