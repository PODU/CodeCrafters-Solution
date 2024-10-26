package main

import (
	"bytes"
	"fmt"
	"sort"
	"strconv"
)

// Bencode, the format torrent files and trackers use. Decoded values are:
//
//	strings      -> []byte (they're often binary, like piece hashes)
//	integers     -> int64
//	lists        -> []any
//	dictionaries -> map[string]any, keys holding the raw bytes
//
// The encoder writes dictionary keys in byte order, so re-encoding a decoded
// value gives back the exact bytes. The info hash depends on that.

type decoder struct {
	data     []byte
	position int
}

// bencodeDecode decodes a whole buffer, which must hold exactly one value.
func bencodeDecode(data []byte) (any, error) {
	value, end, err := bencodeDecodePrefix(data)
	if err != nil {
		return nil, err
	}
	if end != len(data) {
		return nil, fmt.Errorf("trailing data after bencoded value at byte %d", end)
	}
	return value, nil
}

// bencodeDecodePrefix decodes one value from the start, and reports where it
// ended. Some messages have raw bytes after it.
func bencodeDecodePrefix(data []byte) (any, int, error) {
	d := &decoder{data: data}
	value, err := d.next()
	if err != nil {
		return nil, 0, err
	}
	return value, d.position, nil
}

func (d *decoder) next() (any, error) {
	if d.position >= len(d.data) {
		return nil, fmt.Errorf("unexpected end of bencoded data")
	}
	switch kind := d.data[d.position]; {
	case kind == 'i':
		d.position++
		text, err := d.readUntil('e')
		if err != nil {
			return nil, err
		}
		number, err := strconv.ParseInt(text, 10, 64)
		if err != nil {
			return nil, fmt.Errorf("bad integer %q", text)
		}
		return number, nil
	case kind == 'l':
		d.position++
		list := []any{}
		for {
			if d.position >= len(d.data) {
				return nil, fmt.Errorf("unexpected end of bencoded data")
			}
			if d.data[d.position] == 'e' {
				break
			}
			item, err := d.next()
			if err != nil {
				return nil, err
			}
			list = append(list, item)
		}
		d.position++
		return list, nil
	case kind == 'd':
		d.position++
		dictionary := map[string]any{}
		for {
			if d.position >= len(d.data) {
				return nil, fmt.Errorf("unexpected end of bencoded data")
			}
			if d.data[d.position] == 'e' {
				break
			}
			key, err := d.next()
			if err != nil {
				return nil, err
			}
			keyBytes, ok := key.([]byte)
			if !ok {
				return nil, fmt.Errorf("dictionary key at byte %d isn't a string", d.position)
			}
			value, err := d.next()
			if err != nil {
				return nil, err
			}
			dictionary[string(keyBytes)] = value
		}
		d.position++
		return dictionary, nil
	case kind >= '0' && kind <= '9':
		text, err := d.readUntil(':')
		if err != nil {
			return nil, err
		}
		length, err := strconv.Atoi(text)
		if err != nil || length < 0 {
			return nil, fmt.Errorf("bad string length %q", text)
		}
		if d.position+length > len(d.data) {
			return nil, fmt.Errorf("string runs past the end of the data")
		}
		str := make([]byte, length)
		copy(str, d.data[d.position:d.position+length])
		d.position += length
		return str, nil
	default:
		return nil, fmt.Errorf("unexpected byte '%c' at position %d", kind, d.position)
	}
}

func (d *decoder) readUntil(terminator byte) (string, error) {
	end := bytes.IndexByte(d.data[d.position:], terminator)
	if end < 0 {
		return "", fmt.Errorf("unexpected end of bencoded data")
	}
	text := string(d.data[d.position : d.position+end])
	d.position += end + 1
	return text, nil
}

func bencodeEncode(value any) []byte {
	var out bytes.Buffer
	write(value, &out)
	return out.Bytes()
}

func write(value any, out *bytes.Buffer) {
	switch v := value.(type) {
	case []byte:
		out.WriteString(strconv.Itoa(len(v)) + ":")
		out.Write(v)
	case string:
		write([]byte(v), out)
	case int64:
		out.WriteString("i" + strconv.FormatInt(v, 10) + "e")
	case int:
		write(int64(v), out)
	case []any:
		out.WriteByte('l')
		for _, item := range v {
			write(item, out)
		}
		out.WriteByte('e')
	case map[string]any:
		out.WriteByte('d')
		// Bencode wants keys in byte order, which is how Go compares strings.
		keys := make([]string, 0, len(v))
		for key := range v {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		for _, key := range keys {
			write(key, out)
			write(v[key], out)
		}
		out.WriteByte('e')
	default:
		panic(fmt.Sprintf("can't bencode a %T", value))
	}
}
