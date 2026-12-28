package main

import (
	"errors"
	"math/rand/v2"
	"net"
	"os"
	"strings"
	"time"
)

// Clients usually give up after about two seconds, so leave time to answer them anyway.
const upstreamTimeout = time.Second

// forwarder passes questions on to another DNS server. That server only answers
// messages with a single question in them, so each question goes on its own.
type forwarder struct {
	upstream *net.UDPAddr // nil if the address couldn't be resolved at startup
}

// newForwarder looks the upstream address up once. If that fails, every query fails
// later rather than the server refusing to start, as with Java's InetSocketAddress.
// Like Java, it prefers an IPv4 address when the host has both kinds.
func newForwarder(host string, port int) *forwarder {
	ips, err := net.LookupIP(strings.TrimSuffix(strings.TrimPrefix(host, "["), "]"))
	if err != nil || len(ips) == 0 {
		return &forwarder{}
	}
	ip := ips[0]
	for _, candidate := range ips {
		if candidate.To4() != nil {
			ip = candidate
			break
		}
	}
	return &forwarder{&net.UDPAddr{IP: ip, Port: port}}
}

// resolve returns the upstream server's answers to one question, or nil if it never replied.
func (f *forwarder) resolve(q question, recursionDesired bool) ([]resourceRecord, error) {
	if f.upstream == nil {
		return nil, errors.New("unresolved address")
	}
	// A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
	id := uint16(rand.IntN(0x10000))
	query := &message{
		header:    header{id: id, recursionDesired: recursionDesired},
		questions: []question{q},
	}
	packet, err := query.toBytes()
	if err != nil {
		return nil, err
	}

	// Each query gets its own socket, so replies can't get mixed up between goroutines.
	conn, err := net.ListenUDP("udp", nil)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if _, err := conn.WriteToUDP(packet, f.upstream); err != nil {
		return nil, err
	}
	// The deadline is fixed, so stray packets don't get to stretch the wait past it.
	if err := conn.SetReadDeadline(time.Now().Add(upstreamTimeout)); err != nil {
		return nil, err
	}
	buffer := make([]byte, maxDatagram)
	for {
		n, _, err := conn.ReadFromUDP(buffer)
		if errors.Is(err, os.ErrDeadlineExceeded) {
			return nil, nil
		}
		if err != nil {
			return nil, err
		}
		reply, err := parseMessage(buffer[:min(n, maxPacket)])
		if err != nil {
			continue // garbled
		}
		if reply.header.response && reply.header.id == id {
			return reply.answers, nil
		}
	}
}
