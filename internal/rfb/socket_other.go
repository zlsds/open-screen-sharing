//go:build !darwin

package rfb

func configureTCPSocket(fd uintptr) {}
