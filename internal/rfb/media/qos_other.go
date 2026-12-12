//go:build !darwin

package media

func bindMediaSocketInterface(fd uintptr, ifaceIndex int, isIPv6 bool) error { return nil }

func configureMediaSocket(fd uintptr, audio bool) {}
