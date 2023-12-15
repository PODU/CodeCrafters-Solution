package main

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
)

// A packfile is "PACK", a version, an object count, then the objects. Each one
// is either a whole object, or a delta: a recipe for building it from another
// object in the pack. See https://git-scm.com/docs/gitformat-pack

var packTypeNames = map[byte]string{1: "commit", 2: "tree", 3: "blob", 4: "tag"}

const (
	ofsDelta = 6 // the base is given as a distance back in the pack
	refDelta = 7 // the base is given by its hash
)

type pendingDelta struct {
	offset     int
	baseHash   string // for a REF_DELTA
	baseOffset int    // for an OFS_DELTA
	delta      []byte
}

var errTruncated = errors.New("pack ended in the middle of an object")

type packReader struct {
	pack []byte
	pos  int
}

func (p *packReader) byte() (byte, error) {
	if p.pos >= len(p.pack) {
		return 0, errTruncated
	}
	b := p.pack[p.pos]
	p.pos++
	return b, nil
}

// UnpackInto writes every object in the pack to the repository, and returns how many there were.
func UnpackInto(pack []byte, repo *Repository) (int, error) {
	if len(pack) < 12 || string(pack[:4]) != "PACK" {
		return 0, errors.New("server didn't send a packfile")
	}
	count := int(binary.BigEndian.Uint32(pack[8:12]))
	p := &packReader{pack: pack, pos: 12}

	byOffset := map[int]Object{}
	byHash := map[string]Object{}
	var pending []pendingDelta

	store := func(offset int, object Object) error {
		hash, err := repo.Write(object.Type, object.Content)
		byOffset[offset] = object
		byHash[hash] = object
		return err
	}

	for i := 0; i < count; i++ {
		offset := p.pos
		objectType, size, err := p.header()
		if err != nil {
			return 0, err
		}
		switch objectType {
		case ofsDelta:
			distance, err := p.offsetDistance()
			if err != nil {
				return 0, err
			}
			delta, err := p.inflate(size)
			if err != nil {
				return 0, err
			}
			pending = append(pending, pendingDelta{offset: offset, baseOffset: offset - distance, delta: delta})
		case refDelta:
			if p.pos+20 > len(pack) {
				return 0, errTruncated
			}
			baseHash := hex.EncodeToString(pack[p.pos : p.pos+20])
			p.pos += 20
			delta, err := p.inflate(size)
			if err != nil {
				return 0, err
			}
			pending = append(pending, pendingDelta{offset: offset, baseHash: baseHash, delta: delta})
		default:
			name, ok := packTypeNames[objectType]
			if !ok {
				return 0, fmt.Errorf("unknown object type %d in pack", objectType)
			}
			content, err := p.inflate(size)
			if err != nil {
				return 0, err
			}
			if err := store(offset, Object{name, content}); err != nil {
				return 0, err
			}
		}
	}

	// A delta's base may itself be a delta, so keep going until nothing more can be resolved.
	for len(pending) > 0 {
		var waiting []pendingDelta
		for _, d := range pending {
			var base Object
			var found bool
			if d.baseHash != "" {
				if base, found = byHash[d.baseHash]; !found {
					var err error
					base, err = repo.Read(d.baseHash)
					found = err == nil
				}
			} else {
				base, found = byOffset[d.baseOffset]
			}
			if !found {
				waiting = append(waiting, d)
				continue
			}
			content, err := ApplyDelta(base.Content, d.delta)
			if err != nil {
				return 0, err
			}
			if err := store(d.offset, Object{base.Type, content}); err != nil {
				return 0, err
			}
		}
		if len(waiting) == len(pending) {
			return 0, fmt.Errorf("%d delta(s) in the pack have no base object", len(waiting))
		}
		pending = waiting
	}
	return count, nil
}

// header reads an object's type, and its size: a varint whose first 4 bits share a byte with the type.
func (p *packReader) header() (byte, int, error) {
	b, err := p.byte()
	if err != nil {
		return 0, 0, err
	}
	objectType := (b >> 4) & 0x07
	size := int(b & 0x0F)
	for shift := 4; b&0x80 != 0; shift += 7 {
		if b, err = p.byte(); err != nil {
			return 0, 0, err
		}
		size |= int(b&0x7F) << shift
	}
	return objectType, size, nil
}

// offsetDistance reads the OFS_DELTA distance, a varint of its own flavour:
// each continuation adds one before shifting, so no two encodings mean the same number.
func (p *packReader) offsetDistance() (int, error) {
	b, err := p.byte()
	if err != nil {
		return 0, err
	}
	distance := int(b & 0x7F)
	for b&0x80 != 0 {
		if b, err = p.byte(); err != nil {
			return 0, err
		}
		distance = ((distance + 1) << 7) | int(b&0x7F)
	}
	return distance, nil
}

// inflate decompresses the zlib stream at the current position, and moves past exactly the bytes it used.
func (p *packReader) inflate(size int) ([]byte, error) {
	// bytes.Reader is an io.ByteReader, so zlib reads it a byte at a time as it
	// needs to and never past the end of the stream. What's left unread is the rest of the pack.
	input := bytes.NewReader(p.pack[p.pos:])
	reader, err := zlib.NewReader(input)
	if err != nil {
		return nil, fmt.Errorf("corrupt object in pack: %w", err)
	}
	content, err := io.ReadAll(reader)
	if err != nil {
		return nil, fmt.Errorf("corrupt object in pack: %w", err)
	}
	if len(content) != size {
		return nil, fmt.Errorf("pack object is %d bytes, expected %d", len(content), size)
	}
	p.pos = len(p.pack) - input.Len()
	return content, nil
}

// readDeltaSize reads a plain little-endian varint, as used for the two sizes at the start of a delta.
func readDeltaSize(delta []byte, i *int) (int, error) {
	value, shift := 0, 0
	for {
		if *i >= len(delta) {
			return 0, errors.New("delta is truncated")
		}
		b := delta[*i]
		*i++
		value |= int(b&0x7F) << shift
		shift += 7
		if b&0x80 == 0 {
			return value, nil
		}
	}
}

// ApplyDelta builds an object from a base. A delta starts with the base's size
// and the result's size, then a list of instructions: copy a range out of the
// base, or insert new bytes taken from the delta itself.
func ApplyDelta(base, delta []byte) ([]byte, error) {
	i := 0
	baseSize, err := readDeltaSize(delta, &i)
	if err != nil {
		return nil, err
	}
	resultSize, err := readDeltaSize(delta, &i)
	if err != nil {
		return nil, err
	}
	if baseSize != len(base) {
		return nil, fmt.Errorf("delta expects a base of %d bytes, got %d", baseSize, len(base))
	}

	result := make([]byte, 0, resultSize)
	for i < len(delta) {
		instruction := delta[i]
		i++
		switch {
		case instruction&0x80 != 0:
			// Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
			offset, size := 0, 0
			for bit := 0; bit < 7; bit++ {
				if instruction&(1<<bit) == 0 {
					continue
				}
				if i >= len(delta) {
					return nil, errors.New("delta is truncated")
				}
				if bit < 4 {
					offset |= int(delta[i]) << (8 * bit)
				} else {
					size |= int(delta[i]) << (8 * (bit - 4))
				}
				i++
			}
			if size == 0 {
				size = 0x10000 // zero means 64 KiB, the one size that doesn't fit in the bits
			}
			if offset+size > len(base) {
				return nil, errors.New("delta copies from outside its base")
			}
			result = append(result, base[offset:offset+size]...)
		case instruction != 0:
			// Insert the next `instruction` bytes of the delta as they are.
			end := i + int(instruction)
			if end > len(delta) {
				return nil, errors.New("delta is truncated")
			}
			result = append(result, delta[i:end]...)
			i = end
		default:
			return nil, errors.New("delta contains a reserved zero instruction")
		}
	}
	if len(result) != resultSize {
		return nil, fmt.Errorf("delta produced %d bytes, expected %d", len(result), resultSize)
	}
	return result, nil
}
