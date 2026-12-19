package rfb

import (
	"bufio"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha1"
	"crypto/subtle"
	"encoding/binary"
	"hash"
	"io"
	"slices"

	E "github.com/sagernet/sing/common/exceptions"
)

const (
	recordChecksumSize       = sha1.Size
	recordMaximumSize        = 65520
	recordMaximumBody        = recordMaximumSize - 2 - recordChecksumSize
	recordMaxRetainedScratch = 256 << 10
	rekeySize                = 36
)

type recordKeys struct {
	key [16]byte
	iv  [16]byte
}

func unwrapRekey(wrapKey [16]byte, body []byte) (uint32, recordKeys, error) {
	if len(body) != rekeySize {
		return 0, recordKeys{}, E.New("rfb: rekey body is ", len(body), " bytes, want ", rekeySize)
	}
	block, err := aes.NewCipher(wrapKey[:])
	if err != nil {
		return 0, recordKeys{}, err
	}
	var keys recordKeys
	block.Decrypt(keys.key[:], body[4:20])
	block.Decrypt(keys.iv[:], body[20:36])
	return binary.BigEndian.Uint32(body), keys, nil
}

type recordDecoder struct {
	mode     cipher.BlockMode
	hash     hash.Hash
	sequence uint32
	counter  [4]byte
	checksum [recordChecksumSize]byte
}

func (d *recordDecoder) rekey(keys recordKeys) error {
	block, err := aes.NewCipher(keys.key[:])
	if err != nil {
		return err
	}
	d.mode = cipher.NewCBCDecrypter(block, keys.iv[:])
	d.hash = sha1.New()
	return nil
}

type recordEncoder struct {
	mode     cipher.BlockMode
	hash     hash.Hash
	sequence uint32
	counter  [4]byte
	data     []byte
}

func (e *recordEncoder) rekey(keys recordKeys) error {
	block, err := aes.NewCipher(keys.key[:])
	if err != nil {
		return err
	}
	e.mode = cipher.NewCBCEncrypter(block, keys.iv[:])
	e.hash = sha1.New()
	return nil
}

func (e *recordEncoder) encode(wire []byte, messages [][]byte) []byte {
	if len(messages) == 1 {
		data := messages[0]
		for len(data) > 0 {
			chunk := min(len(data), recordMaximumBody)
			wire = e.seal(wire, data[:chunk])
			data = data[chunk:]
		}
		return wire
	}
	total := 0
	for _, message := range messages {
		total += len(message)
	}
	if total == 0 {
		return wire
	}
	if total <= recordMaximumBody {
		return e.sealMessages(wire, messages, total)
	}
	messageIndex, messageOffset := 0, 0
	remaining := total
	for remaining > 0 {
		chunk := min(remaining, recordMaximumBody)
		wire = e.sealMessageChunk(wire, messages, chunk, &messageIndex, &messageOffset)
		remaining -= chunk
	}
	return wire
}

func (e *recordEncoder) sealMessages(output []byte, messages [][]byte, bodyLen int) []byte {
	size := (2 + bodyLen + recordChecksumSize + 15) &^ 15
	start := len(output)
	output = slices.Grow(output, 2+size)[:start+2+size]
	record := output[start:]
	binary.BigEndian.PutUint16(record, uint16(size))
	plaintext := record[2:]
	binary.BigEndian.PutUint16(plaintext, uint16(bodyLen))
	offset := 2
	for _, message := range messages {
		offset += copy(plaintext[offset:], message)
	}
	checksumOffset := size - recordChecksumSize
	clear(plaintext[2+bodyLen : checksumOffset])
	hash := e.hash
	hash.Reset()
	binary.BigEndian.PutUint32(e.counter[:], e.sequence)
	hash.Write(e.counter[:])
	hash.Write(plaintext[:checksumOffset])
	hash.Sum(plaintext[checksumOffset:checksumOffset])
	e.mode.CryptBlocks(plaintext, plaintext)
	e.sequence++
	return output
}

func (e *recordEncoder) sealMessageChunk(output []byte, messages [][]byte, bodyLen int, messageIndex, messageOffset *int) []byte {
	size := (2 + bodyLen + recordChecksumSize + 15) &^ 15
	start := len(output)
	output = slices.Grow(output, 2+size)[:start+2+size]
	record := output[start:]
	binary.BigEndian.PutUint16(record, uint16(size))
	plaintext := record[2:]
	binary.BigEndian.PutUint16(plaintext, uint16(bodyLen))
	position := 2
	remaining := bodyLen
	for remaining > 0 {
		for *messageIndex < len(messages) && *messageOffset == len(messages[*messageIndex]) {
			*messageIndex++
			*messageOffset = 0
		}
		message := messages[*messageIndex]
		n := min(remaining, len(message)-*messageOffset)
		copy(plaintext[position:], message[*messageOffset:*messageOffset+n])
		position += n
		*messageOffset += n
		remaining -= n
	}
	checksumOffset := size - recordChecksumSize
	clear(plaintext[2+bodyLen : checksumOffset])
	hash := e.hash
	hash.Reset()
	binary.BigEndian.PutUint32(e.counter[:], e.sequence)
	hash.Write(e.counter[:])
	hash.Write(plaintext[:checksumOffset])
	hash.Sum(plaintext[checksumOffset:checksumOffset])
	e.mode.CryptBlocks(plaintext, plaintext)
	e.sequence++
	return output
}

func (e *recordEncoder) seal(output []byte, body []byte) []byte {
	size := (2 + len(body) + recordChecksumSize + 15) &^ 15
	start := len(output)
	output = slices.Grow(output, 2+size)[:start+2+size]
	record := output[start:]
	binary.BigEndian.PutUint16(record, uint16(size))
	plaintext := record[2:]
	binary.BigEndian.PutUint16(plaintext, uint16(len(body)))
	copy(plaintext[2:], body)
	checksumOffset := size - recordChecksumSize
	clear(plaintext[2+len(body) : checksumOffset])
	hash := e.hash
	hash.Reset()
	binary.BigEndian.PutUint32(e.counter[:], e.sequence)
	hash.Write(e.counter[:])
	hash.Write(plaintext[:checksumOffset])
	hash.Sum(plaintext[checksumOffset:checksumOffset])
	e.mode.CryptBlocks(plaintext, plaintext)
	e.sequence++
	return output
}

type recordReader struct {
	source    *bufio.Reader
	header    [2]byte
	decoder   recordDecoder
	buffer    []byte
	plaintext []byte
}

func (r *recordReader) Read(data []byte) (int, error) {
	for len(r.plaintext) == 0 {
		err := r.next()
		if err != nil {
			return 0, err
		}
	}
	n := copy(data, r.plaintext)
	r.plaintext = r.plaintext[n:]
	return n, nil
}

func (r *recordReader) next() error {
	_, err := io.ReadFull(r.source, r.header[:])
	if err != nil {
		return err
	}
	size := int(binary.BigEndian.Uint16(r.header[:]))
	if size < 32 || size%16 != 0 {
		return E.New("rfb: record of ", size, " bytes, want at least 32 and a multiple of 16")
	}
	if cap(r.buffer) < size {
		r.buffer = make([]byte, recordMaximumSize)
	}
	ciphertext := r.buffer[:size]
	_, err = io.ReadFull(r.source, ciphertext)
	if err != nil {
		return err
	}
	r.decoder.mode.CryptBlocks(ciphertext, ciphertext)
	checksumOffset := size - recordChecksumSize
	hash := r.decoder.hash
	hash.Reset()
	binary.BigEndian.PutUint32(r.decoder.counter[:], r.decoder.sequence)
	hash.Write(r.decoder.counter[:])
	hash.Write(ciphertext[:checksumOffset])
	checksum := hash.Sum(r.decoder.checksum[:0])
	if subtle.ConstantTimeCompare(checksum, ciphertext[checksumOffset:size]) != 1 {
		return E.New("rfb: checksum mismatch in record ", r.decoder.sequence, " of ", size, " bytes")
	}
	bodySize := int(binary.BigEndian.Uint16(ciphertext))
	if 2+bodySize > checksumOffset {
		return E.New("rfb: record body of ", bodySize, " bytes in a ", size, " byte record")
	}
	r.decoder.sequence++
	r.plaintext = ciphertext[2 : 2+bodySize]
	return nil
}
