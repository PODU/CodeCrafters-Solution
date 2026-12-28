package main

import (
	"bytes"
	"fmt"
	"net"
	"os"
	"strconv"
	"sync"
)

const (
	// maxPacket is how much of a datagram is looked at; anything after it is ignored.
	maxPacket = 4096
	// maxDatagram fits any UDP datagram. Reading into a smaller buffer would cut big
	// datagrams short on Linux, but fail outright on Windows and stop the server.
	maxDatagram = 65536

	placeholderTTL = 60
	notImplemented = 4
	formatError    = 1
)

// placeholderAddress is handed out when there's no upstream server, or it had nothing for us.
var placeholderAddress = []byte{8, 8, 8, 8}

// server listens for DNS queries over UDP and answers each one on its own goroutine.
type server struct {
	forwarder *forwarder // nil means answer everything ourselves
}

func newServer(forwarder *forwarder) *server {
	return &server{forwarder}
}

func (s *server) serve(port int) error {
	conn, err := net.ListenUDP("udp", &net.UDPAddr{Port: port})
	if err != nil {
		return err
	}
	defer conn.Close()
	fmt.Println("Listening on UDP port " + strconv.Itoa(port))
	buffer := make([]byte, maxDatagram)
	for {
		n, client, err := conn.ReadFromUDP(buffer)
		if err != nil {
			return err
		}
		request := bytes.Clone(buffer[:min(n, maxPacket)])
		// Forwarding can take a while, so don't make other clients wait behind it.
		go s.respond(conn, request, client)
	}
}

func (s *server) respond(conn *net.UDPConn, request []byte, client *net.UDPAddr) {
	reply, err := s.answer(request)
	if err == nil && reply != nil {
		_, err = conn.WriteToUDP(reply, client)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "Couldn't answer %v: %v\n", client, err)
	}
}

// answer builds the reply to one request, or returns nil when it's too broken to reply to.
func (s *server) answer(request []byte) ([]byte, error) {
	query, err := parseMessage(request)
	if err != nil {
		// We can still say "format error", as long as there's an ID to reply to.
		if len(request) < 2 {
			return nil, nil
		}
		id := uint16(request[0])<<8 | uint16(request[1])
		return reply(id, 0, false, formatError, nil, nil)
	}

	h := query.header
	if h.response {
		return nil, nil // someone sent us a reply; answering it could start an endless back-and-forth
	}
	if h.opcode != 0 {
		// Only standard queries (opcode 0) are supported.
		return reply(h.id, h.opcode, h.recursionDesired, notImplemented, query.questions, nil)
	}

	// Ask about every question at once, so that several questions take no
	// longer than one. The answers still go out in question order.
	results := make([][]resourceRecord, len(query.questions))
	errs := make([]error, len(query.questions))
	var wg sync.WaitGroup
	for i, q := range query.questions {
		wg.Add(1)
		go func() {
			defer wg.Done()
			results[i], errs[i] = s.answersFor(q, h.recursionDesired)
		}()
	}
	wg.Wait()
	var answers []resourceRecord
	for i := range results {
		if errs[i] != nil {
			return nil, fmt.Errorf("couldn't resolve a question: %w", errs[i])
		}
		answers = append(answers, results[i]...)
	}
	return reply(h.id, 0, h.recursionDesired, 0, query.questions, answers)
}

func (s *server) answersFor(q question, recursionDesired bool) ([]resourceRecord, error) {
	if s.forwarder != nil {
		upstream, err := s.forwarder.resolve(q, recursionDesired)
		if err != nil {
			return nil, err
		}
		if len(upstream) > 0 {
			return upstream, nil
		}
	}
	// Nobody to ask, or they didn't know: answer A questions with a fixed address.
	if q.qtype == typeA && q.class == classIn {
		return []resourceRecord{{q.name, typeA, classIn, placeholderTTL, placeholderAddress}}, nil
	}
	return nil, nil
}

func reply(id uint16, opcode int, recursionDesired bool, responseCode int,
	questions []question, answers []resourceRecord) ([]byte, error) {
	h := header{id: id, response: true, opcode: opcode, recursionDesired: recursionDesired, responseCode: responseCode}
	return (&message{header: h, questions: questions, answers: answers}).toBytes()
}
