package media

import (
	"encoding/binary"

	E "github.com/sagernet/sing/common/exceptions"
)

var (
	errRTPShort              = E.New("media: RTP packet shorter than 12 bytes")
	errRTPVersion            = E.New("media: unsupported RTP version")
	errRTCPUnexpected        = E.New("media: unexpected RTCP packet where RTP was expected")
	errRTPExtensionTruncated = E.New("media: RTP header extension exceeds packet length")
	errRTPHeaderTruncated    = E.New("media: RTP header exceeds packet length")
	errRTPPaddingEmpty       = E.New("media: padded RTP packet has no payload")
	errRTPPaddingInvalid     = E.New("media: invalid RTP padding length")
)

type rtpPacket struct {
	marker        bool
	payloadType   uint8
	sequence      uint16
	timestamp     uint32
	ssrc          uint32
	payloadOffset int
	payload       []byte
}

func isRTCP(datagram []byte) bool {
	return len(datagram) >= 2 && datagram[1] >= 192 && datagram[1] <= 223
}

func parseRTPHeader(data []byte) (rtpPacket, error) {
	if len(data) < 12 {
		return rtpPacket{}, errRTPShort
	}
	if data[0]>>6 != 2 {
		return rtpPacket{}, errRTPVersion
	}
	if isRTCP(data) {
		return rtpPacket{}, errRTCPUnexpected
	}
	packet := rtpPacket{
		marker:      data[1]&0x80 != 0,
		payloadType: data[1] & 0x7f,
		sequence:    binary.BigEndian.Uint16(data[2:]),
		timestamp:   binary.BigEndian.Uint32(data[4:]),
		ssrc:        binary.BigEndian.Uint32(data[8:]),
	}
	offset := 12 + 4*int(data[0]&0x0f)
	if data[0]&0x10 != 0 {
		if len(data) < offset+4 {
			return rtpPacket{}, errRTPExtensionTruncated
		}
		offset += 4 + 4*int(binary.BigEndian.Uint16(data[offset+2:]))
	}
	if offset > len(data) {
		return rtpPacket{}, errRTPHeaderTruncated
	}
	packet.payloadOffset = offset
	return packet, nil
}

func parseRTPPayload(data []byte, packet rtpPacket) (rtpPacket, error) {
	end := len(data)
	if data[0]&0x20 != 0 {
		if end == packet.payloadOffset {
			return rtpPacket{}, errRTPPaddingEmpty
		}
		padding := int(data[end-1])
		if padding == 0 || padding > end-packet.payloadOffset {
			return rtpPacket{}, errRTPPaddingInvalid
		}
		end -= padding
	}
	packet.payload = data[packet.payloadOffset:end]
	return packet, nil
}

func sequenceNewer(a, b uint16) bool {
	return a != b && a-b < 0x8000
}

func timestampNewer(a, b uint32) bool {
	return a != b && a-b < 0x80000000
}

type timestampExtender struct {
	started bool
	last    uint32
	value   int64
}

func (e *timestampExtender) extend(timestamp uint32) int64 {
	if !e.started {
		e.started = true
		e.last = timestamp
		e.value = int64(timestamp)
		return e.value
	}
	e.value += int64(int32(timestamp - e.last))
	e.last = timestamp
	return e.value
}
