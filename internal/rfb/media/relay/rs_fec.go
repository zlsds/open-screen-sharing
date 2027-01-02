package relay

import (
	"encoding/binary"
	"errors"
	"fmt"
)

const (
	// GFPrimitivePoly is the standard GF(2^8) primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11d).
	GFPrimitivePoly = 0x11d

	// MaxDataShards is the maximum supported systematic data shard count k.
	MaxDataShards = 16
	// MaxParityShards is the maximum supported parity shard count m.
	MaxParityShards = 8
)

var (
	ErrInvalidFECParams = errors.New("relay: invalid RS-FEC parameters")
	ErrNotEnoughShards  = errors.New("relay: insufficient shards for RS-FEC recovery")
	ErrCorruptShard     = errors.New("relay: corrupt or mismatched RS-FEC shard")
	ErrSingularMatrix   = errors.New("relay: singular matrix in RS-FEC decode")
)

var (
	gfExp        [512]byte
	gfLog        [256]byte
	gfInv        [256]byte
	gfMulTable   [256][256]byte
	cauchyMatrix [MaxParityShards][MaxDataShards]byte
)

func init() {
	x := 1
	for i := 0; i < 255; i++ {
		gfExp[i] = byte(x)
		gfExp[i+255] = byte(x)
		gfLog[x] = byte(i)
		x <<= 1
		if x&0x100 != 0 {
			x ^= GFPrimitivePoly
		}
	}
	gfExp[510] = gfExp[0]
	gfExp[511] = gfExp[1]

	for a := 1; a < 256; a++ {
		gfInv[a] = gfExp[255-int(gfLog[a])]
	}

	for a := 1; a < 256; a++ {
		la := int(gfLog[a])
		for b := 1; b < 256; b++ {
			gfMulTable[a][b] = gfExp[la+int(gfLog[b])]
		}
	}

	// Build a fixed MaxParityShards x MaxDataShards Cauchy parity matrix using
	// x_i = MaxDataShards + i (16..23) and y_j = j (0..15).
	// Because every x_i and y_j are independent of the group's runtime k <= 16,
	// partial-group flushes (actualK < nominalK) use the exact prefix columns 0..actualK-1
	// with zero coefficient mismatch and full MDS invertibility for any (k, m).
	for i := 0; i < MaxParityShards; i++ {
		xi := byte(MaxDataShards + i)
		for j := 0; j < MaxDataShards; j++ {
			yj := byte(j)
			cauchyMatrix[i][j] = gfInv[xi^yj]
		}
	}
}

// galoisMulAdd computes dst[i] ^= coeff * src[i] in GF(2^8).
func galoisMulAdd(dst, src []byte, coeff byte) {
	n := len(src)
	if n == 0 || coeff == 0 {
		return
	}
	_ = dst[n-1]
	_ = src[n-1]
	if coeff == 1 {
		i := 0
		for ; i+7 < n; i += 8 {
			v := binary.LittleEndian.Uint64(dst[i:i+8]) ^ binary.LittleEndian.Uint64(src[i:i+8])
			binary.LittleEndian.PutUint64(dst[i:i+8], v)
		}
		for ; i < n; i++ {
			dst[i] ^= src[i]
		}
		return
	}
	tbl := &gfMulTable[coeff]
	i := 0
	for ; i+7 < n; i += 8 {
		dst[i] ^= tbl[src[i]]
		dst[i+1] ^= tbl[src[i+1]]
		dst[i+2] ^= tbl[src[i+2]]
		dst[i+3] ^= tbl[src[i+3]]
		dst[i+4] ^= tbl[src[i+4]]
		dst[i+5] ^= tbl[src[i+5]]
		dst[i+6] ^= tbl[src[i+6]]
		dst[i+7] ^= tbl[src[i+7]]
	}
	for ; i < n; i++ {
		dst[i] ^= tbl[src[i]]
	}
}

// RSCodec implements pure-Go GF(2^8) systematic Cauchy Reed-Solomon erasure coding.
// It is stateless and safe for concurrent use across goroutines.
type RSCodec struct{}

// NewRSCodec returns a systematic Cauchy Reed-Solomon codec supporting dynamic
// k in [1..16] and m in [0..8] with bit-for-bit variable-length payload recovery.
func NewRSCodec() *RSCodec {
	return &RSCodec{}
}

// EncodeGroup generates m parity shards for len(packets) variable-length data packets.
//
// Zero-overhead passthrough: when m == 0, EncodeGroup returns (nil, 0, nil) immediately
// with zero allocations or byte copies.
//
// Variable packet lengths are handled transparently by encoding each logical source
// symbol as: [uint16_be(len(pkt)) || pkt || zero-padding to 2+maxOrigLen].
// The original data packets are NOT modified or padded on the wire; only parity shards
// have length 2 + maxOrigLen.
func (c *RSCodec) EncodeGroup(packets [][]byte, m int) (parity [][]byte, maxOrigLen int, err error) {
	return c.EncodeGroupInto(nil, nil, packets, m)
}

// EncodeGroupInto generates m parity shards into caller-provided backing storage
// to avoid per-group heap allocations on hot paths.
func (c *RSCodec) EncodeGroupInto(dstBacking []byte, dstParity [][]byte, packets [][]byte, m int) (parity [][]byte, maxOrigLen int, err error) {
	k := len(packets)
	if k < 1 || k > MaxDataShards || m < 0 || m > MaxParityShards {
		return nil, 0, fmt.Errorf("%w: k=%d m=%d", ErrInvalidFECParams, k, m)
	}
	// Zero-overhead passthrough when FEC is disabled.
	if m == 0 {
		return nil, 0, nil
	}
	for j, pkt := range packets {
		if len(pkt) > MaxPayloadSize {
			return nil, 0, fmt.Errorf("%w: packet %d len=%d > %d", ErrPayloadTooLarge, j, len(pkt), MaxPayloadSize)
		}
		if len(pkt) > maxOrigLen {
			maxOrigLen = len(pkt)
		}
	}

	codedLen := 2 + maxOrigLen
	totalBytes := m * codedLen
	var backing []byte
	if cap(dstBacking) >= totalBytes {
		backing = dstBacking[:totalBytes]
		clear(backing)
	} else {
		backing = make([]byte, totalBytes)
	}
	if cap(dstParity) >= m {
		parity = dstParity[:m]
	} else {
		parity = make([][]byte, m)
	}
	for i := 0; i < m; i++ {
		parity[i] = backing[i*codedLen : (i+1)*codedLen]
	}

	for j, pkt := range packets {
		pktLen := len(pkt)
		lenHi := byte(pktLen >> 8)
		lenLo := byte(pktLen)
		for i := 0; i < m; i++ {
			coeff := cauchyMatrix[i][j]
			tbl := &gfMulTable[coeff]
			p := parity[i]
			p[0] ^= tbl[lenHi]
			p[1] ^= tbl[lenLo]
			if pktLen > 0 {
				galoisMulAdd(p[2:2+pktLen], pkt, coeff)
			}
		}
	}
	return parity, maxOrigLen, nil
}

// DecodeGroup reconstructs any missing data packets (nil entries in data[:k]) using
// available data and parity shards, returning newly recovered slices in a map keyed
// by shard index [0..k-1] alongside the complete slice of k original payloads.
//
// Each non-nil data[j] holds its exact original unpadded bytes.
// Each non-nil parity[i] must have length 2 + maxOrigLen.
func (c *RSCodec) DecodeGroup(k, m int, data [][]byte, parity [][]byte, maxOrigLen int) (complete [][]byte, recoveredIdx []int, err error) {
	return c.decodeGroupInto(nil, nil, nil, k, m, data, parity, maxOrigLen)
}

func (c *RSCodec) decodeGroupInto(
	allocOut func(int) []byte,
	completeDst [][]byte,
	recoveredIdxDst []int,
	k, m int,
	data [][]byte,
	parity [][]byte,
	maxOrigLen int,
) (complete [][]byte, recoveredIdx []int, err error) {
	if k < 1 || k > MaxDataShards || m < 0 || m > MaxParityShards {
		return nil, nil, fmt.Errorf("%w: k=%d m=%d", ErrInvalidFECParams, k, m)
	}
	if len(data) < k || len(parity) < m {
		return nil, nil, fmt.Errorf("%w: data=%d(k=%d) parity=%d(m=%d)", ErrInvalidFECParams, len(data), k, len(parity), m)
	}
	if maxOrigLen < 0 || maxOrigLen > MaxPayloadSize {
		return nil, nil, fmt.Errorf("%w: maxOrigLen=%d", ErrCorruptShard, maxOrigLen)
	}

	var missing [MaxDataShards]int
	missingCount := 0
	for j := 0; j < k; j++ {
		if data[j] == nil {
			missing[missingCount] = j
			missingCount++
		} else if len(data[j]) > maxOrigLen {
			return nil, nil, fmt.Errorf("%w: data shard %d len=%d > maxOrigLen=%d", ErrCorruptShard, j, len(data[j]), maxOrigLen)
		}
	}

	if cap(completeDst) >= k {
		complete = completeDst[:k]
	} else {
		complete = make([][]byte, k)
	}
	copy(complete, data[:k])
	if missingCount == 0 {
		return complete, nil, nil
	}
	if m == 0 {
		return nil, nil, ErrNotEnoughShards
	}

	codedLen := 2 + maxOrigLen
	var availParity [MaxParityShards]int
	availCount := 0
	for i := 0; i < m && availCount < missingCount; i++ {
		if parity[i] != nil {
			if len(parity[i]) != codedLen {
				return nil, nil, fmt.Errorf("%w: parity shard %d len=%d != %d", ErrCorruptShard, i, len(parity[i]), codedLen)
			}
			availParity[availCount] = i
			availCount++
		}
	}
	if availCount < missingCount {
		return nil, nil, fmt.Errorf("%w: missing=%d availParity=%d", ErrNotEnoughShards, missingCount, availCount)
	}

	s := missingCount
	// Stack-allocated residual scratch avoids per-decode heap allocations.
	var resBacking [MaxParityShards * (2 + MaxPayloadSize)]byte
	var res [MaxParityShards][]byte
	for a := 0; a < s; a++ {
		res[a] = resBacking[a*codedLen : (a+1)*codedLen]
		copy(res[a], parity[availParity[a]])
	}

	for j := 0; j < k; j++ {
		pkt := data[j]
		if pkt == nil {
			continue
		}
		pktLen := len(pkt)
		lenHi := byte(pktLen >> 8)
		lenLo := byte(pktLen)
		for a := 0; a < s; a++ {
			coeff := cauchyMatrix[availParity[a]][j]
			tbl := &gfMulTable[coeff]
			r := res[a]
			r[0] ^= tbl[lenHi]
			r[1] ^= tbl[lenLo]
			if pktLen > 0 {
				galoisMulAdd(r[2:2+pktLen], pkt, coeff)
			}
		}
	}

	alloc := func(n int) []byte {
		if allocOut != nil {
			return allocOut(n)
		}
		return make([]byte, n)
	}

	// Fast path for single erasure (s == 1): avoids matrix inversion.
	if s == 1 {
		inv := gfInv[cauchyMatrix[availParity[0]][missing[0]]]
		var recArr [2 + MaxPayloadSize]byte
		rec := recArr[:codedLen]
		galoisMulAdd(rec, res[0], inv)
		origLen := int(binary.BigEndian.Uint16(rec[0:2]))
		if origLen > maxOrigLen {
			return nil, nil, fmt.Errorf("%w: decoded origLen=%d > maxOrigLen=%d", ErrCorruptShard, origLen, maxOrigLen)
		}
		out := alloc(origLen)
		copy(out, rec[2:2+origLen])
		complete[missing[0]] = out
		if cap(recoveredIdxDst) >= 1 {
			recoveredIdx = append(recoveredIdxDst[:0], missing[0])
		} else {
			recoveredIdx = []int{missing[0]}
		}
		return complete, recoveredIdx, nil
	}

	// Build and invert the s x s Cauchy submatrix B[a][b] = P[availParity[a]][missing[b]].
	var sub [MaxParityShards][MaxParityShards]byte
	for a := 0; a < s; a++ {
		for b := 0; b < s; b++ {
			sub[a][b] = cauchyMatrix[availParity[a]][missing[b]]
		}
	}
	inv, err := invertGFMatrix(sub, s)
	if err != nil {
		return nil, nil, err
	}

	if cap(recoveredIdxDst) >= s {
		recoveredIdx = recoveredIdxDst[:0]
	} else {
		recoveredIdx = make([]int, 0, s)
	}
	var recArr [2 + MaxPayloadSize]byte
	recBuf := recArr[:codedLen]
	for a := 0; a < s; a++ {
		clear(recBuf)
		for b := 0; b < s; b++ {
			galoisMulAdd(recBuf, res[b], inv[a][b])
		}
		origLen := int(binary.BigEndian.Uint16(recBuf[0:2]))
		if origLen > maxOrigLen {
			return nil, nil, fmt.Errorf("%w: decoded shard %d origLen=%d > maxOrigLen=%d", ErrCorruptShard, missing[a], origLen, maxOrigLen)
		}
		out := alloc(origLen)
		copy(out, recBuf[2:2+origLen])
		complete[missing[a]] = out
		recoveredIdx = append(recoveredIdx, missing[a])
	}

	return complete, recoveredIdx, nil
}

// invertGFMatrix performs Gauss-Jordan elimination over GF(2^8) on an s x s matrix (s <= MaxParityShards).
func invertGFMatrix(mat [MaxParityShards][MaxParityShards]byte, s int) ([MaxParityShards][MaxParityShards]byte, error) {
	var aug [MaxParityShards][2 * MaxParityShards]byte
	for r := 0; r < s; r++ {
		for c := 0; c < s; c++ {
			aug[r][c] = mat[r][c]
		}
		aug[r][s+r] = 1
	}

	for col := 0; col < s; col++ {
		pivot := -1
		for r := col; r < s; r++ {
			if aug[r][col] != 0 {
				pivot = r
				break
			}
		}
		if pivot == -1 {
			return [MaxParityShards][MaxParityShards]byte{}, ErrSingularMatrix
		}
		if pivot != col {
			aug[col], aug[pivot] = aug[pivot], aug[col]
		}
		invPiv := gfInv[aug[col][col]]
		if invPiv != 1 {
			tbl := &gfMulTable[invPiv]
			for c := col; c < 2*s; c++ {
				aug[col][c] = tbl[aug[col][c]]
			}
		}
		for r := 0; r < s; r++ {
			if r == col {
				continue
			}
			factor := aug[r][col]
			if factor == 0 {
				continue
			}
			tbl := &gfMulTable[factor]
			for c := col; c < 2*s; c++ {
				aug[r][c] ^= tbl[aug[col][c]]
			}
		}
	}

	var inv [MaxParityShards][MaxParityShards]byte
	for r := 0; r < s; r++ {
		for c := 0; c < s; c++ {
			inv[r][c] = aug[r][s+c]
		}
	}
	return inv, nil
}
