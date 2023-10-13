package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
)

// respReader reads commands off a connection, keeping count of the bytes for
// replication offsets.
type respReader struct {
	in        *bufio.Reader
	bytesRead int64
}

func newRespReader(r io.Reader) *respReader {
	return &respReader{in: bufio.NewReaderSize(r, 64*1024)}
}

// readCommand returns the next command, or io.EOF once the other side hangs up.
// An empty command (like a blank inline line) comes back as an empty slice.
func (r *respReader) readCommand() ([]string, error) {
	first, err := r.in.ReadByte()
	if err != nil {
		return nil, err
	}
	r.bytesRead++
	if first != '*' {
		// An "inline" command, which is what you get from typing into telnet or nc.
		rest, err := r.readLine()
		if err != nil {
			return nil, err
		}
		return splitWhitespace(string(first) + rest), nil
	}

	line, err := r.readLine()
	if err != nil {
		return nil, err
	}
	count, err := strconv.Atoi(line)
	if err != nil {
		return nil, fmt.Errorf("protocol error: bad array length %q", line)
	}
	args := make([]string, 0, max(count, 0))
	for i := 0; i < count; i++ {
		if err := r.expect('$'); err != nil {
			return nil, err
		}
		line, err := r.readLine()
		if err != nil {
			return nil, err
		}
		length, err := strconv.Atoi(line)
		if err != nil || length < 0 {
			return nil, fmt.Errorf("protocol error: bad bulk length %q", line)
		}
		data, err := r.readExactly(length + 2)
		if err != nil {
			return nil, err
		}
		args = append(args, string(data[:length]))
	}
	return args, nil
}

func (r *respReader) readLine() (string, error) {
	line, err := r.in.ReadString('\n')
	r.bytesRead += int64(len(line))
	if err != nil {
		if errors.Is(err, io.EOF) {
			return "", io.ErrUnexpectedEOF
		}
		return "", err
	}
	line = line[:len(line)-1]
	return strings.TrimSuffix(line, "\r"), nil
}

// readSnapshot reads what a master sends after FULLRESYNC: like a bulk
// string, minus the trailing \r\n.
func (r *respReader) readSnapshot() ([]byte, error) {
	if err := r.expect('$'); err != nil {
		return nil, err
	}
	line, err := r.readLine()
	if err != nil {
		return nil, err
	}
	length, err := strconv.Atoi(line)
	if err != nil || length < 0 {
		return nil, fmt.Errorf("protocol error: bad snapshot length %q", line)
	}
	return r.readExactly(length)
}

func (r *respReader) readExactly(n int) ([]byte, error) {
	data := make([]byte, n)
	read, err := io.ReadFull(r.in, data)
	r.bytesRead += int64(read)
	if err != nil {
		if errors.Is(err, io.EOF) {
			return nil, io.ErrUnexpectedEOF
		}
		return nil, err
	}
	return data, nil
}

func (r *respReader) expect(want byte) error {
	b, err := r.in.ReadByte()
	if err != nil {
		if errors.Is(err, io.EOF) {
			return io.ErrUnexpectedEOF
		}
		return err
	}
	r.bytesRead++
	if b != want {
		return fmt.Errorf("protocol error: expected %q but got %q", want, b)
	}
	return nil
}

// splitWhitespace splits on ASCII whitespace only, so any other byte stays
// part of a word.
func splitWhitespace(line string) []string {
	return strings.FieldsFunc(line, func(r rune) bool {
		switch r {
		case ' ', '\t', '\n', '\v', '\f', '\r':
			return true
		}
		return false
	})
}
