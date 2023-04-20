package main

import (
	"fmt"
	"math"
	"unicode/utf16"
)

// decodeRecord reads the record format, which is how SQLite stores a row: a header listing
// each column's "serial type", then the column values back to back.
// https://www.sqlite.org/fileformat.html#record_format
//
// Values come back as nil, int64, float64, string or []byte.
func decodeRecord(payload []byte, textEncoding int) ([]any, error) {
	header := &cursor{payload, 0}
	headerSize := int(header.varint()) // this count includes the varint itself
	var serialTypes []int64
	for header.position < headerSize {
		serialTypes = append(serialTypes, header.varint())
	}

	body := &cursor{payload, headerSize}
	values := make([]any, 0, len(serialTypes))
	for _, serialType := range serialTypes {
		value, err := readValue(body, serialType, textEncoding)
		if err != nil {
			return nil, err
		}
		values = append(values, value)
	}
	return values, nil
}

func readValue(body *cursor, serialType int64, textEncoding int) (any, error) {
	switch min(serialType, 12) {
	case 0:
		return nil, nil
	case 1:
		return body.signed(1), nil
	case 2:
		return body.signed(2), nil
	case 3:
		return body.signed(3), nil
	case 4:
		return body.signed(4), nil
	case 5:
		return body.signed(6), nil
	case 6:
		return body.signed(8), nil
	case 7:
		return math.Float64frombits(uint64(body.signed(8))), nil
	case 8:
		return int64(0), nil // the constants 0 and 1 take no space in the body at all
	case 9:
		return int64(1), nil
	case 10, 11:
		return nil, fmt.Errorf("reserved serial type %d", serialType)
	}
	// From 12 up: even numbers are blobs, odd numbers are text.
	if serialType%2 == 0 {
		return body.take(int((serialType - 12) / 2)), nil
	}
	return decodeText(body.take(int((serialType-13)/2)), textEncoding), nil
}

// decodeText turns stored text into a Go string. UTF-8 text is used as it is.
func decodeText(raw []byte, textEncoding int) string {
	if textEncoding == utf8Encoding {
		return string(raw)
	}
	units := make([]uint16, len(raw)/2)
	for i := range units {
		if textEncoding == utf16leEncoding {
			units[i] = uint16(raw[2*i]) | uint16(raw[2*i+1])<<8
		} else {
			units[i] = uint16(raw[2*i])<<8 | uint16(raw[2*i+1])
		}
	}
	return string(utf16.Decode(units))
}
