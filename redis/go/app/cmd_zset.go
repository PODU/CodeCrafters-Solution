package main

import (
	"math"
	"strconv"
	"strings"
)

func (s *server) sortedSetCommands() map[string]handler {
	return map[string]handler{
		"ZADD": s.zadd,
		"ZRANK": func(c *client, args []string) []byte {
			set, _ := getAs[*sortedSet](s.db, arg(args, 1))
			if set == nil {
				return replyNullBulk
			}
			rank, ok := set.rank(arg(args, 2))
			if !ok {
				return replyNullBulk
			}
			return integer(int64(rank))
		},
		"ZRANGE": s.zrange,
		"ZCARD": func(c *client, args []string) []byte {
			set, _ := getAs[*sortedSet](s.db, arg(args, 1))
			if set == nil {
				return integer(0)
			}
			return integer(int64(set.size()))
		},
		"ZSCORE": func(c *client, args []string) []byte {
			set, _ := getAs[*sortedSet](s.db, arg(args, 1))
			if set == nil {
				return replyNullBulk
			}
			score, ok := set.score(arg(args, 2))
			if !ok {
				return replyNullBulk
			}
			return bulk(formatNumber(score))
		},
		"ZREM": s.zrem,
	}
}

func (s *server) zadd(c *client, args []string) []byte {
	key := arg(args, 1)
	pairs := argsFrom(args, 2)
	if len(pairs) == 0 || len(pairs)%2 != 0 {
		panic(arityError{})
	}

	// Parse every score first so a bad one leaves the set untouched.
	scores := make([]float64, len(pairs)/2)
	for i := range scores {
		scores[i] = parseScore(pairs[i*2])
	}

	set, _ := getAs[*sortedSet](s.db, key)
	if set == nil {
		set = newSortedSet()
		s.db.put(key, set)
	}
	var added int64
	for i, score := range scores {
		if set.add(pairs[i*2+1], score) {
			added++
		}
	}
	s.db.touch(key)
	return integer(added)
}

func (s *server) zrange(c *client, args []string) []byte {
	set, _ := getAs[*sortedSet](s.db, arg(args, 1))
	if set == nil {
		return replyEmptyArray
	}
	start, stop, ok := resolveRange(parseInt64(arg(args, 2)), parseInt64(arg(args, 3)), set.size())
	if !ok {
		return replyEmptyArray
	}
	return bulkArray(set.rangeNames(start, stop))
}

func (s *server) zrem(c *client, args []string) []byte {
	key := arg(args, 1)
	set, _ := getAs[*sortedSet](s.db, key)
	if set == nil {
		return integer(0)
	}
	var removed int64
	for _, member := range args[2:] {
		if set.remove(member) {
			removed++
		}
	}
	if set.size() == 0 {
		s.db.remove(key)
	} else if removed > 0 {
		s.db.touch(key)
	}
	return integer(removed)
}

func parseScore(text string) float64 {
	switch strings.ToLower(text) {
	case "inf", "+inf":
		return math.Inf(1)
	case "-inf":
		return math.Inf(-1)
	}
	score, ok := parseFloat(text)
	if !ok || math.IsNaN(score) {
		panic(commandError("ERR value is not a valid float"))
	}
	return score
}

// formatNumber prints a float the way Redis does: no exponent, no trailing
// ".0", and just enough digits to read back the same number. Geo scores like
// 3663832614298053 have to come out whole.
func formatNumber(value float64) string {
	if math.IsInf(value, 0) {
		if value > 0 {
			return "inf"
		}
		return "-inf"
	}
	if value == math.Round(value) && math.Abs(value) < 1e17 {
		return strconv.FormatInt(int64(value), 10)
	}
	return strconv.FormatFloat(value, 'f', -1, 64)
}
