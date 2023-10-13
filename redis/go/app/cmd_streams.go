package main

import (
	"math"
	"strconv"
	"strings"
)

type streamID struct {
	millis, sequence int64
}

var (
	zeroID = streamID{0, 0}
	maxID  = streamID{math.MaxInt64, math.MaxInt64}
)

func (id streamID) compare(other streamID) int {
	if id.millis != other.millis {
		return cmpInt64(id.millis, other.millis)
	}
	return cmpInt64(id.sequence, other.sequence)
}

func cmpInt64(a, b int64) int {
	switch {
	case a < b:
		return -1
	case a > b:
		return 1
	}
	return 0
}

func (id streamID) String() string {
	return strconv.FormatInt(id.millis, 10) + "-" + strconv.FormatInt(id.sequence, 10)
}

type streamEntry struct {
	id     streamID
	fields []string
}

type stream struct {
	entries []streamEntry
	lastID  streamID
}

func (s *server) streamCommands() map[string]handler {
	return map[string]handler{
		"XADD":   s.xadd,
		"XRANGE": s.xrange,
		"XREAD":  s.xread,
	}
}

func (s *server) xadd(c *client, args []string) []byte {
	key := arg(args, 1)
	fields := argsFrom(args, 3)
	if len(fields) == 0 || len(fields)%2 != 0 {
		panic(arityError{})
	}

	st, _ := getAs[*stream](s.db, key)
	last := zeroID
	if st != nil {
		last = st.lastID
	}
	// Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
	id := nextStreamID(args[2], last)
	if st == nil {
		st = &stream{}
		s.db.put(key, st)
	}
	st.entries = append(st.entries, streamEntry{id, append([]string(nil), fields...)})
	st.lastID = id
	s.db.touch(key)
	return bulk(id.String())
}

// nextStreamID handles the three ways to give an ID: 5-3, 5-* and *.
func nextStreamID(requested string, last streamID) streamID {
	var id streamID
	if requested == "*" {
		millis := max(nowMillis(), last.millis)
		id = streamID{millis, 0}
		if millis == last.millis {
			id.sequence = last.sequence + 1
		}
	} else {
		timePart, sequencePart, hasDash := strings.Cut(requested, "-")
		if !hasDash {
			sequencePart = "0"
		}
		millis := parseIDPart(timePart)
		if sequencePart == "*" {
			// Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
			next := int64(0)
			if millis == last.millis {
				next = last.sequence + 1
			} else if millis == 0 {
				next = 1
			}
			id = streamID{millis, next}
		} else {
			id = streamID{millis, parseIDPart(sequencePart)}
		}
	}

	if id.compare(zeroID) == 0 {
		panic(commandError("ERR The ID specified in XADD must be greater than 0-0"))
	}
	if id.compare(last) <= 0 {
		panic(commandError("ERR The ID specified in XADD is equal or smaller than the target stream top item"))
	}
	return id
}

func (s *server) xrange(c *client, args []string) []byte {
	st, _ := getAs[*stream](s.db, arg(args, 1))
	start := parseBound(arg(args, 2), false)
	end := parseBound(arg(args, 3), true)
	if st == nil {
		return replyEmptyArray
	}

	matches := [][]byte{}
	for _, entry := range st.entries {
		if entry.id.compare(start) >= 0 && entry.id.compare(end) <= 0 {
			matches = append(matches, encodeEntry(entry))
		}
	}
	return array(matches)
}

// xread handles XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ...
func (s *server) xread(c *client, args []string) []byte {
	blocking := false
	var blockMillis int64
	streamsAt := -1
	for i := 1; i < len(args) && streamsAt < 0; i++ {
		switch strings.ToUpper(args[i]) {
		case "BLOCK":
			i++
			blockMillis, blocking = parseInt64(arg(args, i)), true
		case "COUNT":
			i++ // accepted, but we always return everything
		case "STREAMS":
			streamsAt = i
		default:
			panic(commandError("ERR syntax error"))
		}
	}
	remaining := len(args) - streamsAt - 1
	if streamsAt < 0 || remaining == 0 || remaining%2 != 0 {
		panic(commandError("ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified."))
	}

	count := remaining / 2
	keys := args[streamsAt+1 : streamsAt+1+count]
	after := make([]streamID, count)
	for i := range count {
		id := args[streamsAt+1+count+i]
		// $ means "only what arrives from now on", so pin it to today's last ID.
		if id == "$" {
			if st, _ := getAs[*stream](s.db, keys[i]); st != nil {
				after[i] = st.lastID
			}
		} else {
			after[i] = parseBound(id, false)
		}
	}

	forever := blocking && blockMillis == 0
	deadline := nowMillis() + blockMillis
	for {
		if found := s.newEntries(keys, after); len(found) > 0 {
			return array(found)
		}
		if forever {
			s.db.wait(0)
			continue
		}
		wait := deadline - nowMillis()
		if !blocking || wait <= 0 {
			return replyNullArray
		}
		s.db.wait(wait)
	}
}

func (s *server) newEntries(keys []string, after []streamID) [][]byte {
	var result [][]byte
	for i, key := range keys {
		st, _ := getAs[*stream](s.db, key)
		if st == nil {
			continue
		}
		var entries [][]byte
		for _, entry := range st.entries {
			if entry.id.compare(after[i]) > 0 {
				entries = append(entries, encodeEntry(entry))
			}
		}
		if len(entries) > 0 {
			result = append(result, array([][]byte{bulk(key), array(entries)}))
		}
	}
	return result
}

// parseBound reads a range end: - and + for the very start and end, and a bare
// time means all of its sequences.
func parseBound(text string, isEnd bool) streamID {
	switch text {
	case "-":
		return zeroID
	case "+":
		return maxID
	}
	timePart, sequencePart, hasDash := strings.Cut(text, "-")
	if !hasDash {
		if isEnd {
			return streamID{parseIDPart(text), math.MaxInt64}
		}
		return streamID{parseIDPart(text), 0}
	}
	return streamID{parseIDPart(timePart), parseIDPart(sequencePart)}
}

func parseIDPart(text string) int64 {
	value, err := strconv.ParseInt(text, 10, 64)
	if err != nil || value < 0 {
		panic(commandError("ERR Invalid stream ID specified as stream command argument"))
	}
	return value
}

func encodeEntry(entry streamEntry) []byte {
	return array([][]byte{bulk(entry.id.String()), bulkArray(entry.fields)})
}
