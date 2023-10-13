package main

import (
	"errors"
	"maps"
	"strconv"
	"strings"
)

// handler runs one command and returns the encoded reply, or nil when nothing
// should be sent back. The caller holds the database lock.
type handler func(c *client, args []string) []byte

// Handlers report errors by panicking with one of these; execute turns them
// into error replies. That keeps the many "is there an argument here, is it a
// number" checks down to one call each.
type (
	commandError  string   // sent back as-is
	arityError    struct{} // wrong number of arguments
	notAnIntError struct{} // a number that doesn't parse
)

const errWrongType = commandError("WRONGTYPE Operation against a key holding the wrong kind of value")

// These change data, so they get copied to replicas and the AOF.
var writeCommands = map[string]bool{
	"SET": true, "DEL": true, "INCR": true, "RPUSH": true, "LPUSH": true, "LPOP": true,
	"XADD": true, "ZADD": true, "ZREM": true, "GEOADD": true, "SETBIT": true, "BITOP": true,
}

var allowedWhileSubscribed = map[string]bool{
	"SUBSCRIBE": true, "UNSUBSCRIBE": true, "PSUBSCRIBE": true, "PUNSUBSCRIBE": true,
	"PING": true, "QUIT": true, "RESET": true,
}

func (s *server) commandTable() map[string]handler {
	table := map[string]handler{}
	for _, group := range []map[string]handler{
		s.serverCommands(),
		s.stringCommands(),
		s.bitmapCommands(),
		s.listCommands(),
		s.streamCommands(),
		s.sortedSetCommands(),
		s.geoCommands(),
		s.pubSubCommands(),
		s.aclCommands(),
		s.replicationCommands(),
	} {
		maps.Copy(table, group)
	}
	return table
}

// handle runs the checks that apply to every command, then the command itself.
func (s *server) handle(c *client, args []string) []byte {
	name := strings.ToUpper(args[0])

	if !c.authenticated && name != "AUTH" {
		return errorReply("NOAUTH Authentication required.")
	}
	if c.isSubscribed() && !allowedWhileSubscribed[name] {
		return errorReply("ERR Can't execute '" + latin1Lower(args[0]) +
			"': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context")
	}

	switch name {
	case "MULTI":
		if c.inTransaction {
			return errorReply("ERR MULTI calls can not be nested")
		}
		c.inTransaction = true
		c.queuedCommands = nil
		c.transactionRejected = false
		return replyOK
	case "EXEC":
		return s.exec(c)
	case "DISCARD":
		if !c.inTransaction {
			return errorReply("ERR DISCARD without MULTI")
		}
		c.inTransaction = false
		c.queuedCommands = nil
		clear(c.watchedVersions)
		return replyOK
	case "WATCH":
		return s.watch(c, args)
	case "UNWATCH":
		clear(c.watchedVersions)
		return replyOK
	}

	if c.inTransaction {
		if _, known := s.handlers[name]; !known {
			// Redis refuses the whole transaction once a command in it can't even be queued.
			c.transactionRejected = true
			return errorReply("ERR unknown command '" + args[0] + "'")
		}
		c.queuedCommands = append(c.queuedCommands, args)
		return simple("QUEUED")
	}
	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	return s.execute(c, args)
}

// executeFromMaster runs a command from our master: no auth, no transactions,
// and the caller decides what to reply.
func (s *server) executeFromMaster(master *client, args []string) {
	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	s.execute(master, args)
}

func (s *server) watch(c *client, args []string) []byte {
	if c.inTransaction {
		return errorReply("ERR WATCH inside MULTI is not allowed")
	}
	if len(args) < 2 {
		return errorReply("ERR wrong number of arguments for 'watch' command")
	}
	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	for _, key := range args[1:] {
		c.watchedVersions[key] = s.db.version(key)
	}
	return replyOK
}

func (s *server) exec(c *client) []byte {
	if !c.inTransaction {
		return errorReply("ERR EXEC without MULTI")
	}
	queued := c.queuedCommands
	c.inTransaction = false
	c.queuedCommands = nil
	if c.transactionRejected {
		clear(c.watchedVersions)
		return errorReply("EXECABORT Transaction discarded because of previous errors.")
	}

	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	// Any change to a watched key since WATCH, even setting it back to the
	// same value, means the transaction was built on stale data.
	stale := false
	for key, version := range c.watchedVersions {
		if s.db.version(key) != version {
			stale = true
		}
	}
	clear(c.watchedVersions)
	if stale {
		return replyNullArray
	}

	replies := make([][]byte, 0, len(queued))
	for _, command := range queued {
		reply := s.execute(c, command)
		if reply == nil {
			reply = replyNullBulk
		}
		replies = append(replies, reply)
	}
	return array(replies)
}

// The caller must hold the database lock.
func (s *server) execute(c *client, args []string) []byte {
	name := strings.ToUpper(args[0])
	h, ok := s.handlers[name]
	if !ok {
		return errorReply("ERR unknown command '" + args[0] + "'")
	}

	reply := runHandler(h, c, args, name)
	if writeCommands[name] && !isError(reply) {
		s.recordWrite(args)
	}
	return reply
}

func runHandler(h handler, c *client, args []string, name string) (reply []byte) {
	defer func() {
		r := recover()
		if r == nil {
			return
		}
		switch e := r.(type) {
		case commandError:
			reply = errorReply(string(e))
		case arityError:
			reply = errorReply("ERR wrong number of arguments for '" + strings.ToLower(name) + "' command")
		case notAnIntError:
			reply = errorReply("ERR value is not an integer or out of range")
		default:
			panic(r)
		}
	}()
	return h(c, args)
}

func (s *server) recordWrite(command []string) {
	if s.replaying {
		return
	}
	if s.aof != nil {
		s.aof.append(command)
	}
	s.replication.propagate(command)
}

// arg and argsFrom fail the command with a wrong-arity error when args is too short.
func arg(args []string, i int) string {
	if i >= len(args) {
		panic(arityError{})
	}
	return args[i]
}

func argsFrom(args []string, i int) []string {
	if i > len(args) {
		panic(arityError{})
	}
	return args[i:]
}

// parseInt64 parses like Java's Long.parseLong would.
func parseInt64(text string) int64 {
	n, err := strconv.ParseInt(text, 10, 64)
	if err != nil {
		panic(notAnIntError{})
	}
	return n
}

// parseInt32 parses like Java's Integer.parseInt would.
func parseInt32(text string) int {
	n, err := strconv.ParseInt(text, 10, 32)
	if err != nil {
		panic(notAnIntError{})
	}
	return int(n)
}

// parseFloat accepts what Java's Double.parseDouble does, near enough: surrounding
// whitespace, a trailing f or d, and Infinity / NaN spelled out in full.
func parseFloat(text string) (float64, bool) {
	t := strings.TrimFunc(text, func(r rune) bool { return r <= ' ' })
	unsigned := strings.TrimLeft(t, "+-")
	switch unsigned {
	case "Infinity", "NaN":
		v, err := strconv.ParseFloat(t, 64)
		return v, err == nil
	}
	if strings.ContainsAny(unsigned, "iInN_") {
		return 0, false // Go would read words like "inf", which Java doesn't
	}
	if n := len(t); n > 1 && strings.ContainsRune("fFdD", rune(t[n-1])) && !strings.HasPrefix(unsigned, "0x") && !strings.HasPrefix(unsigned, "0X") {
		t = t[:n-1]
	}
	v, err := strconv.ParseFloat(t, 64)
	if err != nil && !errors.Is(err, strconv.ErrRange) {
		return 0, false // out of range still gives Java's infinity or zero
	}
	return v, true
}

// latin1Lower lowercases byte by byte, treating each byte as a Latin-1
// character, so arbitrary bytes come back unharmed.
func latin1Lower(text string) string {
	out := []byte(text)
	for i, b := range out {
		if ('A' <= b && b <= 'Z') || (0xC0 <= b && b <= 0xDE && b != 0xD7) {
			out[i] = b + 0x20
		}
	}
	return string(out)
}
