package main

import (
	"math"
	"strconv"
	"strings"
)

// Plain string keys, plus the commands that work on any key.
func (s *server) stringCommands() map[string]handler {
	return map[string]handler{
		"SET": s.set,
		"GET": func(c *client, args []string) []byte {
			value, ok := getAs[string](s.db, arg(args, 1))
			if !ok {
				return replyNullBulk
			}
			return bulk(value)
		},
		"DEL":  s.del,
		"INCR": s.incr,
		"TYPE": func(c *client, args []string) []byte { return simple(s.db.typeOf(arg(args, 1))) },
		"KEYS": s.keys,
	}
}

func (s *server) set(c *client, args []string) []byte {
	key := arg(args, 1)
	var deadline int64
	hasDeadline := false
	for i := 3; i < len(args); i++ {
		switch strings.ToUpper(args[i]) {
		case "EX":
			i++
			deadline, hasDeadline = nowMillis()+parseInt64(arg(args, i))*1000, true
		case "PX":
			i++
			deadline, hasDeadline = nowMillis()+parseInt64(arg(args, i)), true
		default:
			panic(commandError("ERR syntax error"))
		}
	}
	s.db.put(key, arg(args, 2))
	s.db.expireAt(key, deadline, hasDeadline)
	return replyOK
}

func (s *server) del(c *client, args []string) []byte {
	if len(args) < 2 {
		panic(arityError{})
	}
	var removed int64
	for _, key := range args[1:] {
		if s.db.remove(key) {
			removed++
		}
	}
	return integer(removed)
}

func (s *server) incr(c *client, args []string) []byte {
	key := arg(args, 1)
	current, exists := getAs[string](s.db, key)
	var value int64
	if exists {
		n, err := strconv.ParseInt(current, 10, 64)
		if err != nil || n == math.MaxInt64 {
			panic(commandError("ERR value is not an integer or out of range"))
		}
		value = n
	}
	value++
	s.db.put(key, strconv.FormatInt(value, 10))
	return integer(value)
}

func (s *server) keys(c *client, args []string) []byte {
	pattern := compileGlob(arg(args, 1))
	matches := []string{}
	for _, key := range s.db.keys() {
		if pattern.matches(key) {
			matches = append(matches, key)
		}
	}
	return bulkArray(matches)
}
