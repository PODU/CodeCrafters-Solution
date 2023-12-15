package main

import (
	"bytes"
	"fmt"
	"strconv"
)

// PktLineReader reads git's pkt-line framing: four hex digits giving the length
// (including those four digits), then the data. "0000" is a flush packet that
// marks the end of a section, and it carries no data.
type PktLineReader struct {
	data []byte
	pos  int
}

func (r *PktLineReader) HasMore() bool { return r.pos+4 <= len(r.data) }

// Next returns the next line's data, or nil for a flush packet.
func (r *PktLineReader) Next() ([]byte, error) {
	length, err := strconv.ParseUint(string(r.data[r.pos:r.pos+4]), 16, 16)
	if err != nil {
		return nil, fmt.Errorf("malformed pkt-line at byte %d", r.pos)
	}
	if length == 0 {
		r.pos += 4
		return nil, nil
	}
	if length < 4 || r.pos+int(length) > len(r.data) {
		return nil, fmt.Errorf("malformed pkt-line at byte %d", r.pos)
	}
	line := r.data[r.pos+4 : r.pos+int(length)]
	r.pos += int(length)
	return line, nil
}

// Rest is whatever comes after the lines read so far. The packfile, after the upload-pack NAK.
func (r *PktLineReader) Rest() []byte { return r.data[r.pos:] }

func writePktLine(out *bytes.Buffer, line string) {
	fmt.Fprintf(out, "%04x%s", len(line)+4, line)
}

func writeFlush(out *bytes.Buffer) { out.WriteString("0000") }
