package main

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"strconv"
	"strings"
)

var reasons = map[int]string{
	200: "OK",
	201: "Created",
	400: "Bad Request",
	403: "Forbidden",
	404: "Not Found",
	405: "Method Not Allowed",
	413: "Content Too Large",
	431: "Request Header Fields Too Large",
	500: "Internal Server Error",
	501: "Not Implemented",
	505: "HTTP Version Not Supported",
}

type header struct{ name, value string }

// response is an HTTP response, built up and then written out in one go.
type response struct {
	status  int
	headers []header // in the order they were first set
	body    []byte
}

func newResponse(status int) *response {
	return &response{status: status}
}

// textResponse sends text from the request back as the exact bytes the client sent.
// []byte(text) would be UTF-8, turning each non-ASCII byte into two.
func textResponse(text string) *response {
	return newResponse(200).setBody("text/plain", latin1Bytes(text))
}

// setHeader sets a header, replacing any earlier value but keeping its place.
func (r *response) setHeader(name, value string) *response {
	for i := range r.headers {
		if r.headers[i].name == name {
			r.headers[i].value = value
			return r
		}
	}
	r.headers = append(r.headers, header{name, value})
	return r
}

func (r *response) setBody(contentType string, content []byte) *response {
	r.setHeader("Content-Type", contentType)
	r.body = content
	return r
}

// gzip compresses the body. Content-Length, added when writing, then gives the compressed size.
func (r *response) gzip() error {
	var compressed bytes.Buffer
	writer := gzip.NewWriter(&compressed)
	if _, err := writer.Write(r.body); err != nil {
		return err
	}
	if err := writer.Close(); err != nil {
		return err
	}
	r.body = compressed.Bytes()
	r.setHeader("Content-Encoding", "gzip")
	return nil
}

func (r *response) hasBody() bool {
	return len(r.body) > 0
}

// writeTo writes the response. A response to HEAD gets the same headers as GET would, but no body.
func (r *response) writeTo(out *bufio.Writer, includeBody bool) error {
	reason, ok := reasons[r.status]
	if !ok {
		reason = "Unknown"
	}
	var head strings.Builder
	head.WriteString("HTTP/1.1 " + strconv.Itoa(r.status) + " " + reason + "\r\n")
	for _, h := range r.headers {
		head.WriteString(h.name + ": " + h.value + "\r\n")
	}
	// Content-Length is always sent, even when it's 0. Without it, a client on a
	// kept-alive connection can't tell where this response ends and the next begins.
	head.WriteString("Content-Length: " + strconv.Itoa(len(r.body)) + "\r\n")
	head.WriteString("\r\n")
	if _, err := out.WriteString(head.String()); err != nil {
		return err
	}
	if includeBody {
		if _, err := out.Write(r.body); err != nil {
			return err
		}
	}
	return out.Flush()
}
