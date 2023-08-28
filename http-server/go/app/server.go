package main

import (
	"bufio"
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"time"
)

// idleTimeout is how long a kept-alive connection may sit idle before we close it.
const idleTimeout = 30 * time.Second

// server accepts TCP connections and serves HTTP requests on them, one goroutine per connection.
type server struct {
	routes *routes
}

func newServer(routes *routes) *server {
	return &server{routes}
}

func (s *server) serve(port int) error {
	// The tester restarts the program often. Without SO_REUSEADDR, binding can fail
	// while the previous run's sockets are still winding down. Go's net package
	// already sets it on listening sockets on Unix, so there's nothing to do here.
	listener, err := net.Listen("tcp", ":"+strconv.Itoa(port))
	if err != nil {
		return err
	}
	defer listener.Close()
	fmt.Println("Listening on port " + strconv.Itoa(port))
	for {
		conn, err := listener.Accept()
		if err != nil {
			return err
		}
		go s.serveConn(conn)
	}
}

// idleReader pushes the read deadline back before every read, so a connection
// only times out when nothing arrives for idleTimeout, not after idleTimeout in total.
type idleReader struct{ conn net.Conn }

func (r idleReader) Read(p []byte) (int, error) {
	if err := r.conn.SetReadDeadline(time.Now().Add(idleTimeout)); err != nil {
		return 0, err
	}
	return r.conn.Read(p)
}

// serveConn serves requests until one side wants to stop. Read errors (including
// the idle timeout) and write errors just drop the connection: the client went away
// mid-request or mid-response, or went quiet, and there's nothing to tell them.
func (s *server) serveConn(conn net.Conn) {
	defer conn.Close()
	in := bufio.NewReader(idleReader{conn})
	out := bufio.NewWriter(conn)
	for {
		req, err := readRequest(in)
		var bad *badRequest
		if errors.As(err, &bad) {
			newResponse(bad.status).setHeader("Connection", "close").writeTo(out, true)
			return
		}
		if err != nil || req == nil {
			return // an I/O error, or the client hung up
		}

		keepAlive := req.keepAlive()
		resp, err := s.routes.handle(req)
		if err == nil && resp.hasBody() && acceptsGzip(req) {
			err = resp.gzip()
		}
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error handling %s %s: %v\n", req.method, req.target, err)
			resp = newResponse(500)
		}
		if !keepAlive {
			resp.setHeader("Connection", "close")
		} else if req.version == "HTTP/1.0" {
			resp.setHeader("Connection", "keep-alive") // 1.0 clients need to be told it stays open
		}
		if err := resp.writeTo(out, req.method != "HEAD"); err != nil || !keepAlive {
			return
		}
	}
}
