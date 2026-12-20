package rfb

import (
	"bufio"
	"encoding/binary"
	"io"
	"net"
)

type stream struct {
	raw           *bufio.Reader
	source        io.Reader
	scratch       [12]byte
	discardBuffer []byte
}

func newStream(conn net.Conn) *stream {
	raw := bufio.NewReaderSize(conn, 256*1024)
	return &stream{raw: raw, source: raw}
}

func (s *stream) startRecords(keys recordKeys) error {
	if r, ok := s.source.(*recordReader); ok {
		return r.decoder.rekey(keys)
	}
	records := &recordReader{source: s.raw}
	err := records.decoder.rekey(keys)
	if err != nil {
		return err
	}
	s.source = records
	return nil
}

func (s *stream) Read(data []byte) (int, error) {
	err := s.readFull(data)
	if err != nil {
		return 0, err
	}
	return len(data), nil
}

func (s *stream) readFull(data []byte) error {
	_, err := io.ReadFull(s.source, data)
	return err
}

func (s *stream) bytes(length int) ([]byte, error) {
	data := make([]byte, length)
	err := s.readFull(data)
	return data, err
}

func (s *stream) u8() (uint8, error) {
	err := s.readFull(s.scratch[:1])
	return s.scratch[0], err
}

func (s *stream) u16() (uint16, error) {
	err := s.readFull(s.scratch[:2])
	return binary.BigEndian.Uint16(s.scratch[:2]), err
}

func (s *stream) u32() (uint32, error) {
	err := s.readFull(s.scratch[:4])
	return binary.BigEndian.Uint32(s.scratch[:4]), err
}

func (s *stream) discard(length int) error {
	if length <= 0 {
		return nil
	}
	if reader, ok := s.source.(*bufio.Reader); ok {
		n, err := reader.Discard(length)
		if n > 0 && err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		return err
	}
	if s.discardBuffer == nil {
		s.discardBuffer = make([]byte, 4096)
	}
	for length > 0 {
		chunk := min(length, len(s.discardBuffer))
		err := s.readFull(s.discardBuffer[:chunk])
		if err != nil {
			return err
		}
		length -= chunk
	}
	return nil
}
