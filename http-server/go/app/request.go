package main

import (
	"bufio"
	"errors"
	"io"
	"strconv"
	"strings"
)

const (
	maxLine    = 8 * 1024
	maxHeaders = 100
	maxBody    = 16 * 1024 * 1024
)

// request is one parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive.
type request struct {
	method  string
	target  string
	version string
	headers map[string]string
	body    []byte
}

// badRequest means the request was malformed. status is the error to answer with, usually 400.
type badRequest struct {
	status  int
	message string
}

func (e *badRequest) Error() string { return e.message }

func (r *request) header(name string) (string, bool) {
	value, ok := r.headers[strings.ToLower(name)]
	return value, ok
}

// path is the path part of the target, without any "?query".
func (r *request) path() string {
	path, _, _ := strings.Cut(r.target, "?")
	return path
}

// keepAlive says whether the connection should stay open after this request. HTTP/1.1
// keeps it open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
func (r *request) keepAlive() bool {
	connection, _ := r.header("Connection")
	tokens := strings.ToLower(connection)
	if r.version == "HTTP/1.0" {
		return strings.Contains(tokens, "keep-alive")
	}
	return !strings.Contains(tokens, "close")
}

// readRequest reads the next request. It returns nil, nil if the client closed the
// connection cleanly between requests, and a *badRequest if the request was malformed.
// Any other error is an I/O failure.
func readRequest(in *bufio.Reader) (*request, error) {
	requestLine, ok, err := readLine(in)
	// Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
	for err == nil && ok && requestLine == "" {
		requestLine, ok, err = readLine(in)
	}
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, nil
	}

	parts := javaSplit(requestLine, " ")
	if len(parts) != 3 || parts[0] == "" || parts[1] == "" {
		return nil, &badRequest{400, "bad request line: " + requestLine}
	}
	version := parts[2]
	if version != "HTTP/1.1" && version != "HTTP/1.0" {
		return nil, &badRequest{505, "unsupported version " + version}
	}

	headers := map[string]string{}
	for {
		line, ok, err := readLine(in)
		if err != nil {
			return nil, err
		}
		if !ok {
			return nil, &badRequest{400, "connection closed in the middle of the headers"}
		}
		if line == "" {
			break // a blank line ends the headers
		}
		if len(headers) >= maxHeaders {
			return nil, &badRequest{431, "too many headers"}
		}
		colon := strings.IndexByte(line, ':')
		if colon <= 0 {
			return nil, &badRequest{400, "bad header line: " + line}
		}
		name := strings.ToLower(strings.TrimSpace(line[:colon]))
		value := strings.TrimSpace(line[colon+1:])
		// A repeated header is the same as one header with the values joined by commas.
		if first, seen := headers[name]; seen {
			value = first + ", " + value
		}
		headers[name] = value
	}

	body, err := readBody(in, headers)
	if err != nil {
		return nil, err
	}
	return &request{parts[0], parts[1], version, headers, body}, nil
}

func readBody(in *bufio.Reader, headers map[string]string) ([]byte, error) {
	if transferEncoding, ok := headers["transfer-encoding"]; ok {
		if !strings.EqualFold(transferEncoding, "chunked") {
			return nil, &badRequest{501, "unsupported transfer encoding " + transferEncoding}
		}
		return readChunked(in)
	}

	contentLength, ok := headers["content-length"]
	if !ok {
		return []byte{}, nil
	}
	length, err := strconv.ParseInt(contentLength, 10, 64)
	if err != nil || length < 0 {
		return nil, &badRequest{400, "bad Content-Length: " + contentLength}
	}
	if length > maxBody {
		return nil, &badRequest{413, "body too big"}
	}
	body := make([]byte, length)
	if err := readFull(in, body, "connection closed before the whole body arrived"); err != nil {
		return nil, err
	}
	return body, nil
}

// readChunked reads a chunked body: a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0.
func readChunked(in *bufio.Reader) ([]byte, error) {
	body := []byte{}
	for {
		sizeLine, ok, err := readLine(in)
		if err != nil {
			return nil, err
		}
		if !ok {
			return nil, &badRequest{400, "connection closed in the middle of a chunked body"}
		}
		hex, _, _ := strings.Cut(sizeLine, ";") // chunk extensions can follow the size; they're ignored
		size, err := strconv.ParseInt(strings.TrimSpace(hex), 16, 32)
		if err != nil {
			return nil, &badRequest{400, "bad chunk size: " + sizeLine}
		}
		if size < 0 || int64(len(body))+size > maxBody {
			return nil, &badRequest{413, "body too big"}
		}
		if size == 0 {
			// Optional trailer headers follow the last chunk, up to a blank line.
			for {
				trailer, ok, err := readLine(in)
				if err != nil {
					return nil, err
				}
				if !ok || trailer == "" {
					return body, nil
				}
			}
		}
		chunk := make([]byte, size)
		if err := readFull(in, chunk, "connection closed in the middle of a chunk"); err != nil {
			return nil, err
		}
		body = append(body, chunk...)
		if _, _, err := readLine(in); err != nil { // the CRLF after each chunk's data
			return nil, err
		}
	}
}

// readFull fills buf, turning a connection that ends too soon into a 400.
func readFull(in *bufio.Reader, buf []byte, message string) error {
	_, err := io.ReadFull(in, buf)
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		return &badRequest{400, message}
	}
	return err
}

// readLine reads one line, without its line ending. Lines should end in CRLF, but a
// bare LF is accepted too. ok is false at the end of the stream if nothing was read.
func readLine(in *bufio.Reader) (line string, ok bool, err error) {
	var bytes []byte
	for {
		b, err := in.ReadByte()
		if errors.Is(err, io.EOF) {
			if len(bytes) == 0 {
				return "", false, nil
			}
			return "", false, &badRequest{400, "connection closed in the middle of a line"}
		}
		if err != nil {
			return "", false, err
		}
		if b == '\n' {
			break
		}
		bytes = append(bytes, b)
		if len(bytes) > maxLine {
			return "", false, &badRequest{431, "line too long"}
		}
	}
	if n := len(bytes); n > 0 && bytes[n-1] == '\r' {
		bytes = bytes[:n-1]
	}
	return latin1(bytes), true, nil
}

// latin1 decodes ISO-8859-1, the historical charset of HTTP headers, so every byte becomes one character.
func latin1(bytes []byte) string {
	runes := make([]rune, len(bytes))
	for i, b := range bytes {
		runes[i] = rune(b)
	}
	return string(runes)
}

// latin1Bytes undoes latin1, giving back the bytes that were read.
func latin1Bytes(text string) []byte {
	out := make([]byte, 0, len(text))
	for _, r := range text {
		out = append(out, byte(r))
	}
	return out
}

// javaSplit splits like Java's String.split: empty strings at the end are
// dropped, so "GET / HTTP/1.1 " still has three parts but "GET  / HTTP/1.1" has four.
func javaSplit(s, separator string) []string {
	parts := strings.Split(s, separator)
	for len(parts) > 0 && parts[len(parts)-1] == "" {
		parts = parts[:len(parts)-1]
	}
	return parts
}
