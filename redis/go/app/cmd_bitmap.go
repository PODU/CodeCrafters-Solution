package main

import (
	"math/bits"
	"strconv"
	"strings"
)

// Bitmaps aren't a type of their own. They're ordinary strings read and
// written one bit at a time, and bit 0 is the highest bit of the first byte.

// Real Redis stops at 512MB strings, which is 2^32 bits.
const maxBitOffset = 1<<32 - 1

func (s *server) bitmapCommands() map[string]handler {
	return map[string]handler{
		"SETBIT": s.setbit,
		"GETBIT": s.getbit,
		"STRLEN": func(c *client, args []string) []byte {
			return integer(int64(len(s.bytesOf(arg(args, 1)))))
		},
		"BITCOUNT": s.bitcount,
		"BITOP":    s.bitop,
	}
}

func (s *server) setbit(c *client, args []string) []byte {
	key := arg(args, 1)
	offset := parseBitOffset(arg(args, 2))
	bit := arg(args, 3)
	if bit != "0" && bit != "1" {
		panic(commandError("ERR bit is not an integer or out of range"))
	}

	data := []byte(s.bytesOf(key))
	index := int(offset >> 3)
	if index >= len(data) {
		data = append(data, make([]byte, index+1-len(data))...) // new bytes come in as zeros
	}
	mask := byte(0x80 >> (offset & 7))
	previous := int64(0)
	if data[index]&mask != 0 {
		previous = 1
	}
	if bit == "1" {
		data[index] |= mask
	} else {
		data[index] &^= mask
	}
	s.db.put(key, string(data))
	return integer(previous)
}

func (s *server) getbit(c *client, args []string) []byte {
	data := s.bytesOf(arg(args, 1))
	offset := parseBitOffset(arg(args, 2))
	if offset>>3 >= int64(len(data)) {
		return integer(0)
	}
	if data[offset>>3]&byte(0x80>>(offset&7)) != 0 {
		return integer(1)
	}
	return integer(0)
}

func (s *server) bitcount(c *client, args []string) []byte {
	data := s.bytesOf(arg(args, 1))
	start, end := 0, len(data)-1
	if len(args) >= 4 {
		// Byte positions, inclusive, and negative ones count back from the end.
		start = clampIndex(parseInt64(args[2]), len(data))
		end = min(clampIndex(parseInt64(args[3]), len(data)), len(data)-1)
	}

	count := 0
	for i := start; i <= end; i++ {
		count += bits.OnesCount8(data[i])
	}
	return integer(int64(count))
}

func (s *server) bitop(c *client, args []string) []byte {
	operation := strings.ToUpper(arg(args, 1))
	destination := arg(args, 2)
	sources := argsFrom(args, 3)
	if len(sources) == 0 {
		panic(arityError{})
	}
	if operation == "NOT" && len(sources) != 1 {
		panic(commandError("ERR BITOP NOT must be called with a single source key."))
	}

	inputs := make([]string, len(sources))
	length := 0
	for i, source := range sources {
		inputs[i] = s.bytesOf(source)
		length = max(length, len(inputs[i]))
	}
	result := make([]byte, length)
	for i := range result {
		// Shorter inputs act as if they were padded out with zero bytes.
		combined := byteAt(inputs[0], i)
		for _, input := range inputs[1:] {
			b := byteAt(input, i)
			switch operation {
			case "AND":
				combined &= b
			case "OR":
				combined |= b
			case "XOR":
				combined ^= b
			default:
				panic(commandError("ERR syntax error"))
			}
		}
		if operation == "NOT" {
			combined = ^combined
		}
		result[i] = combined
	}

	if length == 0 {
		s.db.remove(destination)
	} else {
		s.db.put(destination, string(result))
		s.db.expireAt(destination, 0, false)
	}
	return integer(int64(length))
}

// bytesOf is the string at key, or "" when there's none.
func (s *server) bytesOf(key string) string {
	value, _ := getAs[string](s.db, key)
	return value
}

func byteAt(data string, index int) byte {
	if index < len(data) {
		return data[index]
	}
	return 0
}

func clampIndex(index int64, length int) int {
	if index < 0 {
		index += int64(length)
	}
	return int(max(0, min(index, int64(^uint32(0)>>1))))
}

func parseBitOffset(text string) int64 {
	offset, err := strconv.ParseInt(text, 10, 64)
	if err != nil || offset < 0 || offset > maxBitOffset {
		panic(commandError("ERR bit offset is not an integer or out of range"))
	}
	return offset
}
