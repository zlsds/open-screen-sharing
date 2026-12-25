package rfb

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/x509"
	"encoding/binary"
	"io"
	"math"
	"math/big"
	"reflect"
	"slices"
	"unsafe"

	E "github.com/sagernet/sing/common/exceptions"
)

const (
	RSAAESUserPassword uint8 = 1
	RSAAESPassword     uint8 = 2
)

// neatvnc decrypts an RSA-AES message only into the space left in its
// 4096-byte message buffer, or in the rest of a ClientCutText it reads in
// pieces, and takes 8192 bytes of messages it cannot place as a hang-up
// (neatvnc 0.9.1, src/stream/rsa-aes.c stream_rsa_aes_read,
// src/server.c on_client_event, process_big_cut_text).
const rsaAESMessageSize = 4096

const rsaAESClientKeyBits = 2048

var errRSAAESMessage = E.New("rfb: RSA-AES message authentication failed")

// For AES blocks, cipher.NewCTR returns an aesCtrWrapper holding *aes.CTR
// whose counter state lives in uint64 fields ivlo, ivhi, and offset.
// Reusing a single CTR instance per eax direction avoids 2 allocations (528 B)
// on every seal/open record while falling back cleanly to cipher.NewCTR if the
// runtime layout ever changes.
type eaxKeyStream struct {
	stream cipher.Stream
	low    *uint64
	high   *uint64
	offset *uint64
}

func newEAXKeyStream(block cipher.Block) *eaxKeyStream {
	var iv [aes.BlockSize]byte
	stream := cipher.NewCTR(block, iv[:])
	wrapper := reflect.ValueOf(stream)
	if wrapper.Kind() != reflect.Struct || wrapper.NumField() != 1 || wrapper.Field(0).Kind() != reflect.Pointer {
		return nil
	}
	ctr := wrapper.Field(0).Elem()
	if ctr.Kind() != reflect.Struct {
		return nil
	}
	s := &eaxKeyStream{
		stream: stream,
		low:    eaxCounterField(ctr, "ivlo"),
		high:   eaxCounterField(ctr, "ivhi"),
		offset: eaxCounterField(ctr, "offset"),
	}
	if s.low == nil || s.high == nil || s.offset == nil || !s.matches(block) {
		return nil
	}
	return s
}

func eaxCounterField(ctr reflect.Value, name string) *uint64 {
	field := ctr.FieldByName(name)
	if !field.IsValid() || field.Kind() != reflect.Uint64 {
		return nil
	}
	return (*uint64)(unsafe.Pointer(field.UnsafeAddr()))
}

func (s *eaxKeyStream) xorKeyStream(high, low uint64, dst, src []byte) {
	if len(src) == 0 {
		return
	}
	*s.high = high
	*s.low = low
	*s.offset = 0
	s.stream.XORKeyStream(dst, src)
}

func (s *eaxKeyStream) matches(block cipher.Block) bool {
	ivs := [][aes.BlockSize]byte{
		{15: 1},
		{0: 0x5a, 7: 0x01, 8: 0xff, 9: 0xff, 10: 0xff, 11: 0xff, 12: 0xff, 13: 0xff, 14: 0xff, 15: 0xf0},
		{0: 0xff, 1: 0xff, 2: 0xff, 3: 0xff, 4: 0xff, 5: 0xff, 6: 0xff, 7: 0xff, 8: 0xff, 9: 0xff, 10: 0xff, 11: 0xff, 12: 0xff, 13: 0xff, 14: 0xff, 15: 0xfe},
	}
	src := make([]byte, 1300)
	for i := range src {
		src[i] = byte(i*31 + 7)
	}
	want := make([]byte, len(src))
	got := make([]byte, len(src))
	for _, iv := range ivs {
		high := binary.BigEndian.Uint64(iv[:8])
		low := binary.BigEndian.Uint64(iv[8:])
		for _, length := range []int{1, 15, 16, 17, 100, len(src)} {
			cipher.NewCTR(block, iv[:]).XORKeyStream(want[:length], src[:length])
			s.xorKeyStream(high, low, got[:length], src[:length])
			if !bytes.Equal(got[:length], want[:length]) {
				return false
			}
			copy(got[:length], src[:length])
			s.xorKeyStream(high, low, got[:length], got[:length])
			if !bytes.Equal(got[:length], want[:length]) {
				return false
			}
		}
	}
	return true
}

func xorBlock16(dst, src *[16]byte) {
	d0 := binary.LittleEndian.Uint64(dst[:8]) ^ binary.LittleEndian.Uint64(src[:8])
	d1 := binary.LittleEndian.Uint64(dst[8:]) ^ binary.LittleEndian.Uint64(src[8:])
	binary.LittleEndian.PutUint64(dst[:8], d0)
	binary.LittleEndian.PutUint64(dst[8:], d1)
}

func xorBlock16Slice(dst *[16]byte, src []byte) {
	_ = src[15]
	d0 := binary.LittleEndian.Uint64(dst[:8]) ^ binary.LittleEndian.Uint64(src[:8])
	d1 := binary.LittleEndian.Uint64(dst[8:]) ^ binary.LittleEndian.Uint64(src[8:16])
	binary.LittleEndian.PutUint64(dst[:8], d0)
	binary.LittleEndian.PutUint64(dst[8:], d1)
}

type eax struct {
	block  cipher.Block
	stream *eaxKeyStream
	double [2][16]byte
	prefix [3][16]byte
	mac    [16]byte
}

func newEAX(key []byte) (*eax, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	mode := &eax{
		block:  block,
		stream: newEAXKeyStream(block),
	}
	var value [16]byte
	block.Encrypt(value[:], value[:])
	mode.prefix[0] = value
	for tag := 1; tag < len(mode.prefix); tag++ {
		prefix := mode.prefix[tag][:]
		prefix[15] = byte(tag)
		block.Encrypt(prefix, prefix)
	}
	for i := range mode.double {
		carry := value[0] >> 7
		for j := range 15 {
			value[j] = value[j]<<1 | value[j+1]>>7
		}
		value[15] = value[15]<<1 ^ carry*0x87
		mode.double[i] = value
	}
	return mode, nil
}

func (e *eax) xorCTR(counter [16]byte, dst, src []byte) {
	if len(src) == 0 {
		return
	}
	if e.stream != nil {
		e.stream.xorKeyStream(binary.BigEndian.Uint64(counter[:8]), binary.BigEndian.Uint64(counter[8:]), dst, src)
		return
	}
	fallback := counter
	cipher.NewCTR(e.block, fallback[:]).XORKeyStream(dst, src)
}

func (e *eax) omac(tag byte, data []byte) [16]byte {
	mac := e.mac[:]
	if len(data) == 0 {
		e.mac = [16]byte{15: tag}
		xorBlock16(&e.mac, &e.double[0])
		e.block.Encrypt(mac, mac)
		return e.mac
	}
	e.mac = e.prefix[tag]
	for len(data) > 16 {
		xorBlock16Slice(&e.mac, data)
		e.block.Encrypt(mac, mac)
		data = data[16:]
	}
	var last [16]byte
	copy(last[:], data)
	if len(data) == 16 {
		xorBlock16(&last, &e.double[0])
	} else {
		last[len(data)] = 0x80
		xorBlock16(&last, &e.double[1])
	}
	xorBlock16(&e.mac, &last)
	e.block.Encrypt(mac, mac)
	return e.mac
}

func (e *eax) seal(dst, nonce, plaintext, header []byte) []byte {
	counter := e.omac(0, nonce)
	tag := e.omac(1, header)
	start := len(dst)
	dst = slices.Grow(dst, len(plaintext)+16)[:start+len(plaintext)]
	e.xorCTR(counter, dst[start:], plaintext)
	mac := e.omac(2, dst[start:])
	xorBlock16(&tag, &counter)
	xorBlock16(&tag, &mac)
	return append(dst, tag[:]...)
}

func (e *eax) open(dst, nonce, sealed, header []byte) ([]byte, error) {
	if len(sealed) < 16 {
		return nil, errRSAAESMessage
	}
	ciphertext, received := sealed[:len(sealed)-16], sealed[len(sealed)-16:]
	counter := e.omac(0, nonce)
	tag := e.omac(1, header)
	mac := e.omac(2, ciphertext)
	xorBlock16(&tag, &counter)
	xorBlock16(&tag, &mac)
	if !hmac.Equal(tag[:], received) {
		return nil, errRSAAESMessage
	}
	start := len(dst)
	dst = slices.Grow(dst, len(ciphertext))[:start+len(ciphertext)]
	e.xorCTR(counter, dst[start:], ciphertext)
	return dst, nil
}

func incrementNonce(nonce *[16]byte) {
	for i := range nonce {
		nonce[i]++
		if nonce[i] != 0 {
			return
		}
	}
}

type rsaAESReader struct {
	source  io.Reader
	in      *eax
	nonce   [16]byte
	header  [2]byte
	message []byte
	pending []byte
}

func (r *rsaAESReader) Read(data []byte) (int, error) {
	for len(r.pending) == 0 {
		_, err := io.ReadFull(r.source, r.header[:])
		if err != nil {
			return 0, err
		}
		length := int(binary.BigEndian.Uint16(r.header[:])) + 16
		r.message = slices.Grow(r.message[:0], length)[:length]
		_, err = io.ReadFull(r.source, r.message)
		if err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		if err != nil {
			return 0, err
		}
		r.pending, err = r.in.open(r.message[:0], r.nonce[:], r.message, r.header[:])
		if err != nil {
			return 0, err
		}
		incrementNonce(&r.nonce)
	}
	n := copy(data, r.pending)
	r.pending = r.pending[n:]
	return n, nil
}

type rsaAESEncoder struct {
	out   *eax
	nonce [16]byte
}

func (e *rsaAESEncoder) encode(wire []byte, messages [][]byte) []byte {
	for _, message := range messages {
		for chunk := range slices.Chunk(message, rsaAESMessageSize) {
			var header [2]byte
			binary.BigEndian.PutUint16(header[:], uint16(len(chunk)))
			wire = append(wire, header[:]...)
			wire = e.out.seal(wire, e.nonce[:], chunk, header[:])
			incrementNonce(&e.nonce)
		}
	}
	return wire
}

func (h *handshake) startRSAAES(variant SecurityType) (uint8, string, error) {
	serverBits, err := h.stream.u32()
	if err != nil {
		return 0, "", E.Cause(err, "read RSA-AES server key")
	}
	if serverBits < 1024 || serverBits > 8192 {
		return 0, "", E.New("rfb: RSA-AES server key of ", serverBits, " bits, want 1024 to 8192")
	}
	serverSize := int(serverBits+7) / 8
	serverPublic, err := h.stream.bytes(2 * serverSize)
	if err != nil {
		return 0, "", E.Cause(err, "read RSA-AES server key")
	}
	exponent := new(big.Int).SetBytes(serverPublic[serverSize:])
	if !exponent.IsInt64() || exponent.Int64() < 3 || exponent.Int64() > math.MaxInt32 {
		return 0, "", E.New("rfb: RSA-AES server key has an unusable public exponent")
	}
	serverKey := &rsa.PublicKey{N: new(big.Int).SetBytes(serverPublic[:serverSize]), E: int(exponent.Int64())}
	der, err := x509.MarshalPKIXPublicKey(serverKey)
	if err != nil {
		return 0, "", E.Cause(err, "encode RSA-AES server key")
	}
	serverFingerprint := fingerprint(der)
	h.logger.Debug("server RSA-AES key", "bits", serverBits, "fingerprint", serverFingerprint)
	serverPublic = append(binary.BigEndian.AppendUint32(nil, serverBits), serverPublic...)

	clientKey, err := rsa.GenerateKey(rand.Reader, rsaAESClientKeyBits)
	if err != nil {
		return 0, "", err
	}
	clientSize := rsaAESClientKeyBits / 8
	clientPublic := binary.BigEndian.AppendUint32(nil, rsaAESClientKeyBits)
	clientPublic = append(clientPublic, clientKey.N.FillBytes(make([]byte, clientSize))...)
	clientPublic = append(clientPublic, big.NewInt(int64(clientKey.E)).FillBytes(make([]byte, clientSize))...)

	randomSize, keySize, newHash := 16, 16, sha1.New
	if variant == SecurityRSAAES256 || variant == SecurityRSAAES256Unencrypted {
		randomSize, keySize, newHash = 32, 32, sha256.New
	}
	digest := func(parts ...[]byte) []byte {
		state := newHash()
		for _, part := range parts {
			state.Write(part)
		}
		return state.Sum(nil)
	}
	clientRandom := randomBytes(randomSize)
	encryptedRandom, err := rsa.EncryptPKCS1v15(rand.Reader, serverKey, clientRandom)
	if err != nil {
		return 0, "", E.Cause(err, "encrypt RSA-AES client random")
	}
	message := slices.Clone(clientPublic)
	message = binary.BigEndian.AppendUint16(message, uint16(len(encryptedRandom)))
	message = append(message, encryptedRandom...)
	err = h.writer.Write([][]byte{message})
	if err != nil {
		return 0, "", err
	}

	length, err := h.stream.u16()
	if err != nil {
		return 0, "", E.Cause(err, "read RSA-AES server random")
	}
	if int(length) != clientSize {
		return 0, "", E.New("rfb: RSA-AES server random of ", length, " bytes, want ", clientSize)
	}
	encryptedRandom, err = h.stream.bytes(int(length))
	if err != nil {
		return 0, "", E.Cause(err, "read RSA-AES server random")
	}
	serverRandom, err := rsa.DecryptPKCS1v15(nil, clientKey, encryptedRandom)
	if err != nil {
		return 0, "", E.Cause(err, "decrypt RSA-AES server random")
	}
	if len(serverRandom) != randomSize {
		return 0, "", E.New("rfb: RSA-AES server random of ", len(serverRandom), " bytes, want ", randomSize)
	}
	in, err := newEAX(digest(clientRandom, serverRandom)[:keySize])
	if err != nil {
		return 0, "", err
	}
	out, err := newEAX(digest(serverRandom, clientRandom)[:keySize])
	if err != nil {
		return 0, "", err
	}
	h.stream.source = &rsaAESReader{source: h.stream.raw, in: in}
	h.writer.SetEncoder((&rsaAESEncoder{out: out}).encode)

	err = h.writer.Write([][]byte{digest(clientPublic, serverPublic)})
	if err != nil {
		return 0, "", err
	}
	serverHash, err := h.stream.bytes(newHash().Size())
	if err != nil {
		return 0, "", E.Cause(err, "read RSA-AES server hash")
	}
	if !hmac.Equal(serverHash, digest(serverPublic, clientPublic)) {
		return 0, "", E.New("rfb: the server's RSA-AES hash does not match the exchanged keys")
	}
	subtype, err := h.stream.u8()
	if err != nil {
		return 0, "", E.Cause(err, "read RSA-AES subtype")
	}
	if subtype != RSAAESUserPassword && subtype != RSAAESPassword {
		return 0, "", E.New("rfb: unknown RSA-AES subtype ", subtype)
	}
	return subtype, serverFingerprint, nil
}

func authenticateRSAAES(h *handshake) ([]byte, error) {
	subtype, serverFingerprint, err := h.startRSAAES(h.method.Type)
	if err != nil {
		return nil, err
	}
	if subtype != h.method.RSAAESSubtype {
		cause := E.Extend(ErrUnsupportedServer, "its RSA-AES login asks for a user name")
		if subtype == RSAAESPassword {
			cause = E.Extend(ErrUnsupportedServer, "its RSA-AES login asks for only a password")
		}
		return nil, h.fallBack(func(method Method) bool {
			return slices.Contains(rsaAESTypes, method.Type)
		}, cause)
	}
	if h.options.VerifyServerKey != nil {
		err = h.options.VerifyServerKey(serverFingerprint, false)
		if err != nil {
			return nil, err
		}
	}
	username, password := h.options.Username, h.options.Password
	if len(username) > 255 {
		return nil, E.New("rfb: user name of ", len(username), " bytes is over the 255-byte limit")
	}
	if len(password) > 255 {
		return nil, E.New("rfb: password is over the 255-byte limit")
	}
	credentials := append([]byte{byte(len(username))}, username...)
	credentials = append(credentials, byte(len(password)))
	credentials = append(credentials, password...)
	err = h.writer.Write([][]byte{credentials})
	if err != nil {
		return nil, err
	}
	if h.method.Type == SecurityRSAAESUnencrypted || h.method.Type == SecurityRSAAES256Unencrypted {
		h.stream.source = h.stream.raw
		h.writer.SetEncoder(nil)
	}
	return nil, nil
}
