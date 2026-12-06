//go:build !darwin

package media

func configureMediaSocket(fd uintptr, audio bool) {}
