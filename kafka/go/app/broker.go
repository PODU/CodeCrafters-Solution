package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
)

const (
	apiProduce                 int16 = 0
	apiFetch                   int16 = 1
	apiVersions                int16 = 18
	apiDescribeTopicPartitions int16 = 75

	logFileName = "00000000000000000000.log"
)

// request is a parsed request header (version 2), followed by the API's own body.
type request struct {
	apiKey        int16
	apiVersion    int16
	correlationID int32
	clientID      *string
	body          *wireReader
}

// broker listens for clients and answers their requests. Each connection gets
// its own goroutine, and requests on one connection are answered in order.
type broker struct {
	addr   string
	logDir string
}

func (b *broker) run() error {
	// net.Listen sets SO_REUSEADDR on Unix, so a quick restart won't trip over the old socket.
	listener, err := net.Listen("tcp", b.addr)
	if err != nil {
		return err
	}
	defer listener.Close()
	for {
		conn, err := listener.Accept()
		if err != nil {
			return err
		}
		go b.serve(conn)
	}
}

func (b *broker) serve(conn net.Conn) {
	defer conn.Close()
	in := bufio.NewReader(conn)
	for {
		var size int32
		if err := binary.Read(in, binary.BigEndian, &size); err != nil {
			if !errors.Is(err, io.EOF) {
				// The client hanging up between requests is how connections normally end.
				fmt.Fprintln(os.Stderr, "Dropping a connection:", err)
			}
			return
		}
		if size < 0 {
			fmt.Fprintln(os.Stderr, "Dropping a connection: negative message size")
			return
		}
		message := make([]byte, size)
		if _, err := io.ReadFull(in, message); err != nil {
			fmt.Fprintln(os.Stderr, "Dropping a connection:", err)
			return
		}

		response, err := b.respond(parseHeader(message))
		if err != nil {
			fmt.Fprintln(os.Stderr, "Dropping a connection:", err)
			return
		}
		out := binary.BigEndian.AppendUint32(make([]byte, 0, 4+len(response)), uint32(len(response)))
		if _, err := conn.Write(append(out, response...)); err != nil {
			fmt.Fprintln(os.Stderr, "Dropping a connection:", err)
			return
		}
	}
}

func parseHeader(message []byte) *request {
	r := newWireReader(message)
	req := &request{
		apiKey:        r.int16(),
		apiVersion:    r.int16(),
		correlationID: r.int32(),
		clientID:      r.nullableString(),
	}
	r.skipTaggedFields()
	req.body = r
	return req
}

// respond builds the response without its size prefix: the response header, then the body.
func (b *broker) respond(req *request) ([]byte, error) {
	if req.body.err != nil {
		return nil, req.body.err
	}
	w := (&wireWriter{}).int32(req.correlationID)

	// ApiVersions always uses the old response header with no tagged fields, so
	// that even a client that doesn't know which versions we speak can read it.
	if req.apiKey == apiVersions {
		return w.raw(respondAPIVersions(req)).bytes(), nil
	}

	var respond func(*clusterMetadata) ([]byte, error)
	switch req.apiKey {
	case apiDescribeTopicPartitions:
		respond = func(m *clusterMetadata) ([]byte, error) { return respondDescribeTopicPartitions(req, m) }
	case apiFetch:
		respond = func(m *clusterMetadata) ([]byte, error) { return respondFetch(req, m, b.logDir) }
	case apiProduce:
		respond = func(m *clusterMetadata) ([]byte, error) { return respondProduce(req, m, b.logDir) }
	default:
		return nil, fmt.Errorf("unsupported API key %d", req.apiKey)
	}

	metadata, err := loadClusterMetadata(b.logDir)
	if err != nil {
		return nil, err
	}
	body, err := respond(metadata)
	if err != nil {
		return nil, err
	}
	return w.emptyTaggedFields().raw(body).bytes(), nil
}
