package relay

import (
	"encoding/binary"
	"errors"
	"fmt"
	"slices"
)

const (
	// ProtocolMagic identifies OpenScreenSharing relay outer UDP datagrams ("OS").
	ProtocolMagic uint16 = 0x4F53
	// ProtocolVersion is the wire format version for the outer relay header.
	ProtocolVersion uint8 = 1

	// HeaderSize is the exact byte size of the compact binary outer header.
	//
	// Wire layout (big-endian, 20 bytes):
	//   [0..1]   Magic       (2B)  0x4F53
	//   [2]      Version     (1B)  1
	//   [3]      Type        (1B)  PacketType
	//   [4..7]   SessionID   (4B)  opaque relay session identifier
	//   [8]      LegID       (1B)  LegVideo1 / LegVideo2 / LegAudio
	//   [9]      Flags       (1B)  Flag* bitmask
	//   [10..13] OuterSeq    (4B)  contiguous data seq (or group base seq for FECParity)
	//   [14..15] FECGroupID  (2B)  FEC block identifier
	//   [16]     FECIdx      (1B)  shard index (0..k-1 data, 0..m-1 parity)
	//   [17]     FECK        (1B)  data shard count k (1..16)
	//   [18]     FECM        (1B)  parity shard count m (0..8)
	//   [19]     Reserved    (1B)  reserved (0)
	HeaderSize = 20

	// ParityOrigLenSize is the 2-byte alignment prefix carried immediately after
	// the 20-byte outer header on TypeFECParity packets. It holds the group's
	// maximum original payload length so receivers know the exact RS symbol size
	// (2 + OrigLen) even if the longest source packet in the group was lost.
	ParityOrigLenSize = 2

	// ParityHeaderSize is the total header size on TypeFECParity packets (22 bytes).
	ParityHeaderSize = HeaderSize + ParityOrigLenSize

	// Path-MTU overhead math for outer relay datagrams:
	//
	//   Outer wire framing:
	//     - TypeData / TypeRTX / TypeUplink: HeaderSize = 20B
	//     - TypeFECParity: ParityHeaderSize (22B = 20B Header + 2B OrigLen)
	//                      + 2B RS coded length prefix inside shard = 24B
	//
	//   Total outer overhead (including worst-case FEC parity):
	//     - IPv4 (20B) + UDP (8B) + ParityHeader (22B) + 2B RS len = 52B
	//       * 1500B LAN IPv4 MTU:       1500 - 52 = 1448B -> 1440B ceiling fits cleanly
	//       * 1420B Tailscale IPv4 MTU: 1420 - 52 = 1368B -> 1360B fits cleanly (8B margin)
	//     - IPv6 (40B) + UDP (8B) + ParityHeader (22B) + 2B RS len = 72B
	//       * 1500B LAN IPv6 MTU:       1500 - 72 = 1428B -> 1360B..1400B fits cleanly
	//       * 1420B Tailscale IPv6 MTU: 1420 - 72 = 1348B -> 1340B fits cleanly (8B margin)
	//
	// MaxIngressDatagramSize is the maximum opaque ingress UDP datagram accepted
	// by SenderRelay and reassembled by ReceiverRelay (matches macOS lo0 MTU 16384).
	MaxIngressDatagramSize = 16384

	// FragmentHeaderSize is the 4-byte shard header prepended to each shard of a
	// fragmented ingress datagram: [FragMsgID:2B BE][FragIdx:1B][FragCount:1B].
	FragmentHeaderSize = 4

	// MaxPayloadSize is the hard protocol upper ceiling (1440B).
	MaxPayloadSize = 1440

	// DefaultTunnelMaxPayloadSize (1180B) is the universal safe per-tunnel payload
	// budget: outer wire size is <= 1232B (IPv4) / 1252B (IPv6), staying strictly
	// below the 1280B IPv6 / Tailscale utun / 5G cellular / QUIC / WireGuard MTU
	// floor even behind router SNAT, PPPoE, or Surge tunnels.
	DefaultTunnelMaxPayloadSize = 1180

	// DefaultIPv6TailscaleMaxPayloadSize matches the universal 1180B safe floor
	// (40B IPv6 + 8B UDP + 22B ParityHeader + 2B RS len = 72B -> 1252B <= 1280B).
	DefaultIPv6TailscaleMaxPayloadSize = 1180

	// MinTunnelMaxPayloadSize is the minimum configurable tunnel payload ceiling.
	MinTunnelMaxPayloadSize = 512

	// MaxNACKBlocks caps NACK entries per packet to stay well under MaxPayloadSize.
	MaxNACKBlocks = 64

	nackBlockWireSize = 12
	pingPayloadSize   = 16
	pongPayloadSize   = 20
	telemetryWireSize = 36
)

// PacketType identifies the outer relay packet kind.
type PacketType uint8

const (
	TypeData        PacketType = 1
	TypeFECParity   PacketType = 2
	TypeNACK        PacketType = 3
	TypeRTX         PacketType = 4
	TypeControlPing PacketType = 5
	TypeControlPong PacketType = 6
	TypeTelemetry   PacketType = 7
	TypeUplink      PacketType = 8
)

func (t PacketType) String() string {
	switch t {
	case TypeData:
		return "Data"
	case TypeFECParity:
		return "FECParity"
	case TypeNACK:
		return "NACK"
	case TypeRTX:
		return "RTX"
	case TypeControlPing:
		return "ControlPing"
	case TypeControlPong:
		return "ControlPong"
	case TypeTelemetry:
		return "Telemetry"
	case TypeUplink:
		return "Uplink"
	default:
		return fmt.Sprintf("Unknown(%d)", uint8(t))
	}
}

// LegID identifies which Apple media stream leg an outer packet carries.
type LegID uint8

const (
	LegVideo1 LegID = 0
	LegVideo2 LegID = 1
	LegAudio  LegID = 2
)

func (l LegID) String() string {
	switch l {
	case LegVideo1:
		return "Video1"
	case LegVideo2:
		return "Video2"
	case LegAudio:
		return "Audio"
	default:
		return fmt.Sprintf("Leg(%d)", uint8(l))
	}
}

// Outer header flags.
const (
	FlagFrameEnd      uint8 = 1 << 0 // End of video frame / RTP marker boundary
	FlagFECEnabled    uint8 = 1 << 1 // Packet belongs to an active FEC group (m > 0)
	FlagPartialFlush  uint8 = 1 << 2 // FEC group flushed early (actual FECK < nominal k)
	FlagCongestionECN uint8 = 1 << 3 // Congestion advisory flag
	FlagUplink        uint8 = 1 << 4 // Uplink packet from client ReceiverRelay -> Mac SenderRelay
	FlagRTCP          uint8 = 1 << 5 // Opaque SRTCP payload (bypasses video FEC batching)
	FlagFIR           uint8 = 1 << 6 // Uplink keyframe request (cancels stale pre-FIR RTX entries)
	FlagDuplicate     uint8 = 1 << 7 // 1+1 redundant duplicate (audio or FIR); deduped by OuterSeq
)

// Extended header flags carried in Header.Reserved (byte 19).
// All 8 bits of Header.Flags (byte 9) are already assigned.
const (
	// ExtFlagFragmented marks a shard belonging to a relay-fragmented ingress
	// datagram (payload starts with the 4-byte FragmentHeader). When set on a
	// TypeFECParity packet, all source data shards in that FEC group are fragmented.
	ExtFlagFragmented uint8 = 1 << 0
)

// AppendFragmentHeader encodes the 4-byte relay fragment header into dst.
func AppendFragmentHeader(dst []byte, msgID uint16, idx, count uint8) []byte {
	dst = binary.BigEndian.AppendUint16(dst, msgID)
	dst = append(dst, idx, count)
	return dst
}

// ParseFragmentHeader decodes the 4-byte relay fragment header from src.
func ParseFragmentHeader(src []byte) (msgID uint16, idx, count uint8, data []byte, ok bool) {
	if len(src) < FragmentHeaderSize {
		return 0, 0, 0, nil, false
	}
	msgID = binary.BigEndian.Uint16(src[0:2])
	idx = src[2]
	count = src[3]
	if count == 0 || idx >= count {
		return 0, 0, 0, nil, false
	}
	return msgID, idx, count, src[FragmentHeaderSize:], true
}

// IsRTCPPayload reports whether an opaque RTP/RTCP datagram has an RFC 5761 RTCP
// payload type (192..223) without decrypting or modifying any byte.
func IsRTCPPayload(payload []byte) bool {
	return len(payload) >= 2 && payload[1] >= 192 && payload[1] <= 223
}

var (
	ErrPacketTooShort    = errors.New("relay: packet shorter than outer header")
	ErrBadMagic          = errors.New("relay: invalid protocol magic")
	ErrUnsupportedVer    = errors.New("relay: unsupported protocol version")
	ErrPayloadTooLarge   = errors.New("relay: payload exceeds MTU-safe MaxPayloadSize")
	ErrInvalidPacketType = errors.New("relay: invalid packet type")
	ErrMalformedPayload  = errors.New("relay: malformed control or parity payload")
	ErrInvalidSessionID  = errors.New("relay: non-zero SessionID required in relay mode")
	ErrInvalidConfig     = errors.New("relay: invalid relay configuration")
)

// Header represents the 20-byte binary outer header plus OrigLen alignment
// metadata for TypeFECParity packets.
type Header struct {
	Magic      uint16
	Version    uint8
	Type       PacketType
	SessionID  uint32
	LegID      LegID
	Flags      uint8
	OuterSeq   uint32
	FECGroupID uint16
	FECIdx     uint8
	FECK       uint8
	FECM       uint8
	Reserved   uint8

	// OrigLen is serialized as a 2-byte big-endian field immediately following
	// the 20-byte header for TypeFECParity packets (representing the group's max
	// original payload length). For TypeData/TypeRTX it is populated on decode
	// from len(payload) and does not occupy extra wire bytes.
	OrigLen uint16
}

// MarshalHeader encodes the 20-byte outer header into dst (which must have len >= HeaderSize).
func MarshalHeader(dst []byte, h Header) error {
	if len(dst) < HeaderSize {
		return ErrPacketTooShort
	}
	magic := h.Magic
	if magic == 0 {
		magic = ProtocolMagic
	}
	ver := h.Version
	if ver == 0 {
		ver = ProtocolVersion
	}
	binary.BigEndian.PutUint16(dst[0:2], magic)
	dst[2] = ver
	dst[3] = uint8(h.Type)
	binary.BigEndian.PutUint32(dst[4:8], h.SessionID)
	dst[8] = uint8(h.LegID)
	dst[9] = h.Flags
	binary.BigEndian.PutUint32(dst[10:14], h.OuterSeq)
	binary.BigEndian.PutUint16(dst[14:16], h.FECGroupID)
	dst[16] = h.FECIdx
	dst[17] = h.FECK
	dst[18] = h.FECM
	dst[19] = h.Reserved
	return nil
}

// UnmarshalHeader decodes the 20-byte outer header from src.
func UnmarshalHeader(src []byte) (Header, error) {
	if len(src) < HeaderSize {
		return Header{}, ErrPacketTooShort
	}
	magic := binary.BigEndian.Uint16(src[0:2])
	if magic != ProtocolMagic {
		return Header{}, fmt.Errorf("%w: 0x%04x", ErrBadMagic, magic)
	}
	ver := src[2]
	if ver != ProtocolVersion {
		return Header{}, fmt.Errorf("%w: %d", ErrUnsupportedVer, ver)
	}
	pt := PacketType(src[3])
	if pt < TypeData || pt > TypeUplink {
		return Header{}, fmt.Errorf("%w: %d", ErrInvalidPacketType, pt)
	}
	return Header{
		Magic:      magic,
		Version:    ver,
		Type:       pt,
		SessionID:  binary.BigEndian.Uint32(src[4:8]),
		LegID:      LegID(src[8]),
		Flags:      src[9],
		OuterSeq:   binary.BigEndian.Uint32(src[10:14]),
		FECGroupID: binary.BigEndian.Uint16(src[14:16]),
		FECIdx:     src[16],
		FECK:       src[17],
		FECM:       src[18],
		Reserved:   src[19],
	}, nil
}

// AppendPacket encodes a complete outer relay datagram (header + optional parity OrigLen + payload)
// into dst and returns the extended slice. Enforces MTU payload bounds.
func AppendPacket(dst []byte, h Header, payload []byte) ([]byte, error) {
	switch h.Type {
	case TypeData, TypeRTX, TypeUplink:
		if len(payload) > MaxPayloadSize {
			return nil, fmt.Errorf("%w: %d > %d", ErrPayloadTooLarge, len(payload), MaxPayloadSize)
		}
		needed := HeaderSize + len(payload)
		start := len(dst)
		dst = slices.Grow(dst, needed)[:start+needed]
		if err := MarshalHeader(dst[start:], h); err != nil {
			return nil, err
		}
		copy(dst[start+HeaderSize:], payload)
		return dst, nil

	case TypeFECParity:
		// Parity payload contains the RS-coded [2B pktLen || pktData || pad], so max is 2 + MaxPayloadSize.
		if int(h.OrigLen) > MaxPayloadSize || len(payload) != int(h.OrigLen)+2 {
			return nil, fmt.Errorf("%w: parity len=%d origLen=%d", ErrMalformedPayload, len(payload), h.OrigLen)
		}
		needed := ParityHeaderSize + len(payload)
		start := len(dst)
		dst = slices.Grow(dst, needed)[:start+needed]
		if err := MarshalHeader(dst[start:], h); err != nil {
			return nil, err
		}
		binary.BigEndian.PutUint16(dst[start+HeaderSize:start+ParityHeaderSize], h.OrigLen)
		copy(dst[start+ParityHeaderSize:], payload)
		return dst, nil

	case TypeNACK, TypeControlPing, TypeControlPong, TypeTelemetry:
		if len(payload) > MaxPayloadSize {
			return nil, fmt.Errorf("%w: %d > %d", ErrPayloadTooLarge, len(payload), MaxPayloadSize)
		}
		needed := HeaderSize + len(payload)
		start := len(dst)
		dst = slices.Grow(dst, needed)[:start+needed]
		if err := MarshalHeader(dst[start:], h); err != nil {
			return nil, err
		}
		copy(dst[start+HeaderSize:], payload)
		return dst, nil

	default:
		return nil, fmt.Errorf("%w: %d", ErrInvalidPacketType, h.Type)
	}
}

// ParsePacket decodes a wire datagram into its Header and payload slice (zero-copy view into src).
func ParsePacket(src []byte) (Header, []byte, error) {
	h, err := UnmarshalHeader(src)
	if err != nil {
		return Header{}, nil, err
	}
	switch h.Type {
	case TypeData, TypeRTX, TypeUplink:
		payload := src[HeaderSize:]
		if len(payload) > MaxPayloadSize {
			return Header{}, nil, fmt.Errorf("%w: %d", ErrPayloadTooLarge, len(payload))
		}
		h.OrigLen = uint16(len(payload))
		return h, payload, nil

	case TypeFECParity:
		if len(src) < ParityHeaderSize+2 {
			return Header{}, nil, fmt.Errorf("%w: parity datagram too short (%dB)", ErrMalformedPayload, len(src))
		}
		h.OrigLen = binary.BigEndian.Uint16(src[HeaderSize:ParityHeaderSize])
		payload := src[ParityHeaderSize:]
		if int(h.OrigLen) > MaxPayloadSize || len(payload) != int(h.OrigLen)+2 {
			return Header{}, nil, fmt.Errorf("%w: parity len=%d does not match origLen+2=%d", ErrMalformedPayload, len(payload), int(h.OrigLen)+2)
		}
		return h, payload, nil

	default:
		payload := src[HeaderSize:]
		if len(payload) > MaxPayloadSize {
			return Header{}, nil, fmt.Errorf("%w: %d", ErrPayloadTooLarge, len(payload))
		}
		return h, payload, nil
	}
}

// NACKBlock encodes up to 65 missing OuterSeq numbers in 12 bytes:
// BaseSeq is missing, and bit i (0..63) of Bitmask indicates BaseSeq + 1 + i is missing.
type NACKBlock struct {
	BaseSeq uint32
	Bitmask uint64
}

// AppendNACKPayload encodes a slice of NACKBlocks.
func AppendNACKPayload(dst []byte, blocks []NACKBlock) []byte {
	n := len(blocks)
	if n > MaxNACKBlocks {
		n = MaxNACKBlocks
	}
	dst = binary.BigEndian.AppendUint16(dst, uint16(n))
	for i := 0; i < n; i++ {
		dst = binary.BigEndian.AppendUint32(dst, blocks[i].BaseSeq)
		dst = binary.BigEndian.AppendUint64(dst, blocks[i].Bitmask)
	}
	return dst
}

// ParseNACKPayload decodes NACKBlocks from a TypeNACK packet payload.
func ParseNACKPayload(src []byte) ([]NACKBlock, error) {
	return parseNACKPayloadInto(nil, src)
}

func parseNACKPayloadInto(dst []NACKBlock, src []byte) ([]NACKBlock, error) {
	if len(src) < 2 {
		return nil, fmt.Errorf("%w: NACK too short", ErrMalformedPayload)
	}
	count := int(binary.BigEndian.Uint16(src[0:2]))
	if count > MaxNACKBlocks || len(src) < 2+count*nackBlockWireSize {
		return nil, fmt.Errorf("%w: NACK count=%d len=%d", ErrMalformedPayload, count, len(src))
	}
	blocks := slices.Grow(dst[:0], count)[:count]
	off := 2
	for i := 0; i < count; i++ {
		blocks[i] = NACKBlock{
			BaseSeq: binary.BigEndian.Uint32(src[off : off+4]),
			Bitmask: binary.BigEndian.Uint64(src[off+4 : off+12]),
		}
		off += nackBlockWireSize
	}
	return blocks, nil
}

// ControlPing carries a forward timing probe from SenderRelay to ReceiverRelay,
// including SenderRelay's latest smoothed RTT so ReceiverRelay can pace NACK retries accurately.
type ControlPing struct {
	SendTimeNS int64
	ProbeSeq   uint32
	RTTUS      uint32
}

// AppendPingPayload encodes ControlPing (16 bytes).
func AppendPingPayload(dst []byte, p ControlPing) []byte {
	dst = binary.BigEndian.AppendUint64(dst, uint64(p.SendTimeNS))
	dst = binary.BigEndian.AppendUint32(dst, p.ProbeSeq)
	dst = binary.BigEndian.AppendUint32(dst, p.RTTUS)
	return dst
}

// ParsePingPayload decodes ControlPing.
func ParsePingPayload(src []byte) (ControlPing, error) {
	if len(src) < pingPayloadSize {
		return ControlPing{}, fmt.Errorf("%w: ping len=%d", ErrMalformedPayload, len(src))
	}
	return ControlPing{
		SendTimeNS: int64(binary.BigEndian.Uint64(src[0:8])),
		ProbeSeq:   binary.BigEndian.Uint32(src[8:12]),
		RTTUS:      binary.BigEndian.Uint32(src[12:16]),
	}, nil
}

// ControlPong echoes ControlPing with receiver arrival time for RTT measurement.
type ControlPong struct {
	SendTimeNS int64
	RecvTimeNS int64
	ProbeSeq   uint32
}

// AppendPongPayload encodes ControlPong (20 bytes).
func AppendPongPayload(dst []byte, p ControlPong) []byte {
	dst = binary.BigEndian.AppendUint64(dst, uint64(p.SendTimeNS))
	dst = binary.BigEndian.AppendUint64(dst, uint64(p.RecvTimeNS))
	dst = binary.BigEndian.AppendUint32(dst, p.ProbeSeq)
	return dst
}

// ParsePongPayload decodes ControlPong.
func ParsePongPayload(src []byte) (ControlPong, error) {
	if len(src) < pongPayloadSize {
		return ControlPong{}, fmt.Errorf("%w: pong len=%d", ErrMalformedPayload, len(src))
	}
	return ControlPong{
		SendTimeNS: int64(binary.BigEndian.Uint64(src[0:8])),
		RecvTimeNS: int64(binary.BigEndian.Uint64(src[8:16])),
		ProbeSeq:   binary.BigEndian.Uint32(src[16:20]),
	}, nil
}

// TelemetryReport carries compact dual-layer link and logical stream metrics
// from ReceiverRelay back to SenderRelay.
type TelemetryReport struct {
	TimestampNS             int64
	RawLossPermille         uint16 // 0..1000 (0.1% units)
	UnrecoveredLossPermille uint16 // 0..1000 (0.1% units)
	MaxBurstLen             uint8
	CongestionState         uint8  // 0=None, 1=Elevated, 2=Active
	CleanOWRDUS             uint32 // Clean non-recovered OWRD in microseconds
	PhysicalOWRDUS          uint32 // Physical queuing delay in microseconds
	RTTUS                   uint32 // Smoothed RTT in microseconds
	FECRecovered            uint32 // Cumulative FEC recoveries
	RTXRecovered            uint32 // Cumulative RTX recoveries
	RecommendedM            uint8  // Receiver-computed target FEC parity shards
	BurstAvgTenths          uint8  // EWMA burst length in 0.1-packet units (distinguishes bursty vs random loss)
}

// AppendTelemetryPayload encodes TelemetryReport (36 bytes).
func AppendTelemetryPayload(dst []byte, t TelemetryReport) []byte {
	dst = binary.BigEndian.AppendUint64(dst, uint64(t.TimestampNS))
	dst = binary.BigEndian.AppendUint16(dst, t.RawLossPermille)
	dst = binary.BigEndian.AppendUint16(dst, t.UnrecoveredLossPermille)
	dst = append(dst, t.MaxBurstLen, t.CongestionState)
	dst = binary.BigEndian.AppendUint32(dst, t.CleanOWRDUS)
	dst = binary.BigEndian.AppendUint32(dst, t.PhysicalOWRDUS)
	dst = binary.BigEndian.AppendUint32(dst, t.RTTUS)
	dst = binary.BigEndian.AppendUint32(dst, t.FECRecovered)
	dst = binary.BigEndian.AppendUint32(dst, t.RTXRecovered)
	dst = append(dst, t.RecommendedM, t.BurstAvgTenths)
	return dst
}

// ParseTelemetryPayload decodes TelemetryReport.
func ParseTelemetryPayload(src []byte) (TelemetryReport, error) {
	if len(src) < telemetryWireSize {
		return TelemetryReport{}, fmt.Errorf("%w: telemetry len=%d", ErrMalformedPayload, len(src))
	}
	return TelemetryReport{
		TimestampNS:             int64(binary.BigEndian.Uint64(src[0:8])),
		RawLossPermille:         binary.BigEndian.Uint16(src[8:10]),
		UnrecoveredLossPermille: binary.BigEndian.Uint16(src[10:12]),
		MaxBurstLen:             src[12],
		CongestionState:         src[13],
		CleanOWRDUS:             binary.BigEndian.Uint32(src[14:18]),
		PhysicalOWRDUS:          binary.BigEndian.Uint32(src[18:22]),
		RTTUS:                   binary.BigEndian.Uint32(src[22:26]),
		FECRecovered:            binary.BigEndian.Uint32(src[26:30]),
		RTXRecovered:            binary.BigEndian.Uint32(src[30:34]),
		RecommendedM:            src[34],
		BurstAvgTenths:          src[35],
	}, nil
}
