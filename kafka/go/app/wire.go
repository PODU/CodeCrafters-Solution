package main

import (
	"encoding/binary"
	"errors"
)

var errShortBuffer = errors.New("kafka: message ended unexpectedly")

// wireReader reads Kafka's primitive types. Everything is big-endian.
// "Compact" types belong to the newer flexible versions: their lengths are
// unsigned varints holding length + 1, so 0 can mean null.
//
// Errors are sticky: after the first short read every method returns zero
// values, and err says what went wrong. Callers check it once at the end.
type wireReader struct {
	data []byte
	pos  int
	err  error
}

func newWireReader(data []byte) *wireReader {
	return &wireReader{data: data}
}

func (r *wireReader) next(n int) []byte {
	if r.err != nil {
		return nil
	}
	if n < 0 || r.pos+n > len(r.data) {
		r.err = errShortBuffer
		return nil
	}
	b := r.data[r.pos : r.pos+n]
	r.pos += n
	return b
}

func (r *wireReader) int8() int8 {
	if b := r.next(1); b != nil {
		return int8(b[0])
	}
	return 0
}

func (r *wireReader) int16() int16 {
	if b := r.next(2); b != nil {
		return int16(binary.BigEndian.Uint16(b))
	}
	return 0
}

func (r *wireReader) int32() int32 {
	if b := r.next(4); b != nil {
		return int32(binary.BigEndian.Uint32(b))
	}
	return 0
}

func (r *wireReader) int64() int64 {
	if b := r.next(8); b != nil {
		return int64(binary.BigEndian.Uint64(b))
	}
	return 0
}

func (r *wireReader) uuid() [16]byte {
	var id [16]byte
	copy(id[:], r.next(16))
	return id
}

// bytes returns a copy, so the result outlives the buffer it came from.
func (r *wireReader) bytes(n int) []byte {
	if b := r.next(n); b != nil {
		return append([]byte{}, b...)
	}
	return nil
}

// unsignedVarint: seven bits per byte, low bits first. The top bit says another byte follows.
func (r *wireReader) unsignedVarint() uint64 {
	var value uint64
	for shift := 0; shift < 64; shift += 7 {
		b := r.next(1)
		if b == nil {
			return 0
		}
		value |= uint64(b[0]&0x7F) << shift
		if b[0]&0x80 == 0 {
			return value
		}
	}
	r.err = errors.New("kafka: varint too long")
	return 0
}

// varint reads a zigzag-encoded signed varint, so small negative numbers stay small: 0, -1, 1, -2...
func (r *wireReader) varint() int64 {
	raw := r.unsignedVarint()
	return int64(raw>>1) ^ -int64(raw&1)
}

// nullableString is the old-style string: an int16 length, -1 for null.
func (r *wireReader) nullableString() *string {
	n := r.int16()
	if n < 0 {
		return nil
	}
	s := string(r.next(int(n)))
	return &s
}

// compactString returns "" for a null string, which is all this broker needs.
func (r *wireReader) compactString() string {
	n := int(r.unsignedVarint()) - 1
	if n < 0 {
		return ""
	}
	return string(r.next(n))
}

// compactArrayLength returns the element count, or -1 for a null array.
func (r *wireReader) compactArrayLength() int {
	return int(r.unsignedVarint()) - 1
}

// compactBytes reads COMPACT_RECORDS: raw record batch bytes, nil when null.
func (r *wireReader) compactBytes() []byte {
	n := int(r.unsignedVarint()) - 1
	if n < 0 {
		return nil
	}
	return r.bytes(n)
}

// We never use any tagged fields, so they're skipped.
func (r *wireReader) skipTaggedFields() {
	count := r.unsignedVarint()
	for i := uint64(0); i < count && r.err == nil; i++ {
		r.unsignedVarint() // tag
		r.next(int(r.unsignedVarint()))
	}
}

type wireWriter struct {
	buf []byte
}

func (w *wireWriter) int8(v int8) *wireWriter {
	w.buf = append(w.buf, byte(v))
	return w
}

func (w *wireWriter) bool(v bool) *wireWriter {
	if v {
		return w.int8(1)
	}
	return w.int8(0)
}

func (w *wireWriter) int16(v int16) *wireWriter {
	w.buf = binary.BigEndian.AppendUint16(w.buf, uint16(v))
	return w
}

func (w *wireWriter) int32(v int32) *wireWriter {
	w.buf = binary.BigEndian.AppendUint32(w.buf, uint32(v))
	return w
}

func (w *wireWriter) int64(v int64) *wireWriter {
	w.buf = binary.BigEndian.AppendUint64(w.buf, uint64(v))
	return w
}

func (w *wireWriter) raw(b []byte) *wireWriter {
	w.buf = append(w.buf, b...)
	return w
}

func (w *wireWriter) uuid(id [16]byte) *wireWriter {
	return w.raw(id[:])
}

func (w *wireWriter) unsignedVarint(v uint64) *wireWriter {
	w.buf = binary.AppendUvarint(w.buf, v)
	return w
}

func (w *wireWriter) compactString(s string) *wireWriter {
	return w.unsignedVarint(uint64(len(s)) + 1).raw([]byte(s))
}

func (w *wireWriter) nullCompactString() *wireWriter {
	return w.unsignedVarint(0)
}

// compactBytes writes COMPACT_RECORDS. Null and empty differ: nil is written as 0, empty as 1.
func (w *wireWriter) compactBytes(b []byte) *wireWriter {
	if b == nil {
		return w.unsignedVarint(0)
	}
	return w.unsignedVarint(uint64(len(b)) + 1).raw(b)
}

// arrayLength starts a compact array of n elements.
func (w *wireWriter) arrayLength(n int) *wireWriter {
	return w.unsignedVarint(uint64(n) + 1)
}

func (w *wireWriter) compactInt32Array(values []int32) *wireWriter {
	w.arrayLength(len(values))
	for _, v := range values {
		w.int32(v)
	}
	return w
}

// emptyTaggedFields ends every flexible-version structure.
func (w *wireWriter) emptyTaggedFields() *wireWriter {
	return w.unsignedVarint(0)
}

func (w *wireWriter) bytes() []byte {
	return w.buf
}
