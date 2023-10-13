package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// Reading RDB snapshots. Only string values are supported, which covers the
// challenge. The file layout is described at https://rdb.fnordig.de/file_format.html

const (
	rdbMetadata      = 0xFA
	rdbResizeDB      = 0xFB
	rdbExpireMillis  = 0xFC
	rdbExpireSeconds = 0xFD
	rdbSelectDB      = 0xFE
	rdbEnd           = 0xFF
	rdbStringValue   = 0x00
)

var errRDBTruncated = errors.New("RDB data ends too early")

// A missing file just means we start out empty.
func loadRDBFile(path string, db *database) error {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return loadRDB(data, db)
}

type rdbReader struct {
	data []byte
	pos  int
}

func loadRDB(data []byte, db *database) error {
	r := &rdbReader{data: data}
	header, err := r.take(9)
	if err != nil {
		return err
	}
	if !strings.HasPrefix(string(header), "REDIS") {
		return errors.New("not an RDB file")
	}

	var expiresAt int64
	hasExpiry := false
	for r.pos < len(r.data) {
		opcode, _ := r.byte()
		switch opcode {
		case rdbMetadata:
			if _, err := r.readString(); err != nil { // name
				return err
			}
			if _, err := r.readString(); err != nil { // value
				return err
			}
		case rdbSelectDB:
			if _, err := r.readLength(); err != nil {
				return err
			}
		case rdbResizeDB:
			if _, err := r.readLength(); err != nil { // how many keys
				return err
			}
			if _, err := r.readLength(); err != nil { // how many of them expire
				return err
			}
		case rdbExpireSeconds:
			b, err := r.take(4)
			if err != nil {
				return err
			}
			expiresAt, hasExpiry = int64(binary.LittleEndian.Uint32(b))*1000, true
		case rdbExpireMillis:
			b, err := r.take(8)
			if err != nil {
				return err
			}
			expiresAt, hasExpiry = int64(binary.LittleEndian.Uint64(b)), true
		case rdbEnd:
			return nil // a checksum follows, which we don't bother checking
		case rdbStringValue:
			key, err := r.readString()
			if err != nil {
				return err
			}
			value, err := r.readString()
			if err != nil {
				return err
			}
			if !hasExpiry || expiresAt > nowMillis() {
				db.put(key, value)
				db.expireAt(key, expiresAt, hasExpiry)
			}
			hasExpiry = false
		default:
			return fmt.Errorf("unsupported RDB value type %d", opcode)
		}
	}
	return nil
}

func (r *rdbReader) take(n int) ([]byte, error) {
	if n < 0 || r.pos+n > len(r.data) {
		return nil, errRDBTruncated
	}
	b := r.data[r.pos : r.pos+n]
	r.pos += n
	return b, nil
}

func (r *rdbReader) byte() (byte, error) {
	b, err := r.take(1)
	if err != nil {
		return 0, err
	}
	return b[0], nil
}

// readLength reads a length. The top two bits of the first byte say how it's
// stored: 6 bits, 14 bits, or a full 4 bytes. 0b11 means it's not a length at
// all but one of the special string encodings, which readString deals with.
func (r *rdbReader) readLength() (int, error) {
	first, err := r.byte()
	if err != nil {
		return 0, err
	}
	switch first >> 6 {
	case 0:
		return int(first & 0x3F), nil
	case 1:
		next, err := r.byte()
		if err != nil {
			return 0, err
		}
		return int(first&0x3F)<<8 | int(next), nil
	case 2:
		b, err := r.take(4)
		if err != nil {
			return 0, err
		}
		return int(int32(binary.BigEndian.Uint32(b))), nil
	}
	return 0, fmt.Errorf("expected a length but found encoding %d", first&0x3F)
}

func (r *rdbReader) readString() (string, error) {
	if r.pos >= len(r.data) {
		return "", errRDBTruncated
	}
	first := r.data[r.pos]
	if first>>6 == 3 {
		r.pos++
		// Small numbers are stored as little-endian integers rather than text.
		switch first & 0x3F {
		case 0:
			b, err := r.take(1)
			if err != nil {
				return "", err
			}
			return strconv.Itoa(int(int8(b[0]))), nil
		case 1:
			b, err := r.take(2)
			if err != nil {
				return "", err
			}
			return strconv.Itoa(int(int16(binary.LittleEndian.Uint16(b)))), nil
		case 2:
			b, err := r.take(4)
			if err != nil {
				return "", err
			}
			return strconv.Itoa(int(int32(binary.LittleEndian.Uint32(b)))), nil
		}
		return "", errors.New("LZF-compressed strings aren't supported")
	}
	n, err := r.readLength()
	if err != nil {
		return "", err
	}
	b, err := r.take(n)
	if err != nil {
		return "", err
	}
	return string(b), nil
}
