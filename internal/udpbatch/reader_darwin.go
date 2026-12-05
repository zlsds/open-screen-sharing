package udpbatch

import (
	"net"
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// XNU's msghdr_x, used by recvmsg_x on both Darwin architectures.
type messageHeader struct {
	name          *byte
	nameLength    uint32
	iov           *unix.Iovec
	iovCount      int32
	control       *byte
	controlLength uint32
	flags         int32
	dataLength    uint64
}

type darwinReader struct {
	raw     syscall.RawConn
	headers []messageHeader
	iov     []unix.Iovec
	storage [][]byte
	packets [][]byte
	readErr error
	read    func(uintptr) bool
}

func New(conn *net.UDPConn, packetSize, batchSize int) (Reader, bool) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return nil, false
	}
	r := &darwinReader{
		raw: raw, headers: make([]messageHeader, batchSize),
		iov: make([]unix.Iovec, batchSize), storage: make([][]byte, batchSize),
		packets: make([][]byte, 0, batchSize),
	}
	slab := make([]byte, packetSize*batchSize)
	for i := range r.headers {
		data := slab[i*packetSize : (i+1)*packetSize]
		r.storage[i] = data
		r.iov[i].Base = &data[0]
		r.iov[i].SetLen(len(data))
		r.headers[i].iov = &r.iov[i]
		r.headers[i].iovCount = 1
	}
	r.read = r.readAvailable
	return r, true
}

func (r *darwinReader) Read() ([][]byte, error) {
	r.readErr = nil
	r.packets = r.packets[:0]
	if err := r.raw.Read(r.read); err != nil {
		return nil, err
	}
	return r.packets, r.readErr
}

func (r *darwinReader) Release() {}

func (r *darwinReader) readAvailable(fd uintptr) bool {
	for {
		count, _, errno := unix.Syscall6(unix.SYS_RECVMSG_X, fd, uintptr(unsafe.Pointer(&r.headers[0])), uintptr(len(r.headers)), 0, 0, 0)
		switch errno {
		case syscall.EINTR:
			continue
		case syscall.EAGAIN:
			return false
		case 0:
			if count == 0 {
				return false
			}
			for i := range int(count) {
				header := &r.headers[i]
				if header.flags&unix.MSG_TRUNC == 0 && header.dataLength <= uint64(len(r.storage[i])) {
					n := int(header.dataLength)
					r.packets = append(r.packets, r.storage[i][:n:n])
				}
				header.flags, header.dataLength = 0, 0
			}
		default:
			r.readErr = os.NewSyscallError("recvmsg_x", errno)
		}
		return true
	}
}
