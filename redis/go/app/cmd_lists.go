package main

import (
	"math"
	"slices"
)

type list struct {
	items []string
}

// popTicket marks one BLPOP call's place in the queue for each of its keys.
type popTicket struct{ _ byte } // not zero-size, so every ticket has its own address

func (s *server) listCommands() map[string]handler {
	return map[string]handler{
		"RPUSH":  func(c *client, args []string) []byte { return s.push(args, false) },
		"LPUSH":  func(c *client, args []string) []byte { return s.push(args, true) },
		"LRANGE": s.lrange,
		"LLEN": func(c *client, args []string) []byte {
			l, _ := getAs[*list](s.db, arg(args, 1))
			if l == nil {
				return integer(0)
			}
			return integer(int64(len(l.items)))
		},
		"LPOP":  s.lpop,
		"BLPOP": s.blpop,
	}
}

func (s *server) push(args []string, atFront bool) []byte {
	key := arg(args, 1)
	values := argsFrom(args, 2)
	if len(values) == 0 {
		panic(arityError{})
	}

	l, _ := getAs[*list](s.db, key)
	if l == nil {
		l = &list{}
		s.db.put(key, l)
	}
	for _, value := range values {
		if atFront {
			l.items = slices.Insert(l.items, 0, value) // so LPUSH a b c gives c b a, like Redis
		} else {
			l.items = append(l.items, value)
		}
	}
	s.db.touch(key)
	return integer(int64(len(l.items)))
}

func (s *server) lrange(c *client, args []string) []byte {
	l, _ := getAs[*list](s.db, arg(args, 1))
	if l == nil {
		return replyEmptyArray
	}
	start, stop, ok := resolveRange(parseInt64(arg(args, 2)), parseInt64(arg(args, 3)), len(l.items))
	if !ok {
		return replyEmptyArray
	}
	return bulkArray(l.items[start : stop+1])
}

func (s *server) lpop(c *client, args []string) []byte {
	key := arg(args, 1)
	l, _ := getAs[*list](s.db, key)
	if len(args) < 3 {
		if l == nil {
			return replyNullBulk
		}
		return bulk(s.removeFirst(key, l, 1)[0])
	}

	count := parseInt32(args[2])
	if count < 0 {
		panic(commandError("ERR value is out of range, must be positive"))
	}
	if l == nil {
		return replyNullArray
	}
	return bulkArray(s.removeFirst(key, l, count))
}

func (s *server) blpop(c *client, args []string) []byte {
	if len(args) < 3 {
		panic(arityError{})
	}
	keys := args[1 : len(args)-1]
	seconds, ok := parseFloat(args[len(args)-1])
	if !ok {
		panic(commandError("ERR timeout is not a float or out of range"))
	}
	if seconds < 0 {
		panic(commandError("ERR timeout is negative"))
	}

	ticket := &popTicket{}
	for _, key := range keys {
		s.waiting[key] = append(s.waiting[key], ticket)
	}
	defer func() {
		for _, key := range keys {
			queue := slices.DeleteFunc(s.waiting[key], func(t *popTicket) bool { return t == ticket })
			if len(queue) == 0 {
				delete(s.waiting, key)
			} else {
				s.waiting[key] = queue
			}
		}
		s.db.notifyAll() // the next client in line may be able to go now
	}()

	forever := seconds == 0
	deadline := nowMillis() + int64(math.Ceil(seconds*1000))
	for {
		for _, key := range keys {
			l, _ := getAs[*list](s.db, key)
			if l != nil && s.waiting[key][0] == ticket {
				value := s.removeFirst(key, l, 1)[0]
				// Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
				s.recordWrite([]string{"LPOP", key})
				return bulkArray([]string{key, value})
			}
		}
		if forever {
			s.db.wait(0)
			continue
		}
		remaining := deadline - nowMillis()
		if remaining <= 0 {
			return replyNullArray
		}
		s.db.wait(remaining)
	}
}

func (s *server) removeFirst(key string, l *list, count int) []string {
	n := min(count, len(l.items))
	taken := slices.Clone(l.items[:n])
	l.items = slices.Delete(l.items, 0, n)
	if len(l.items) == 0 {
		s.db.remove(key) // Redis never keeps an empty list around
	} else {
		s.db.touch(key)
	}
	return taken
}

// resolveRange turns Redis-style inclusive start and stop indexes, where
// negative values count back from the end, into real ones. ok is false when
// the range is empty.
func resolveRange(start, stop int64, length int) (int, int, bool) {
	n := int64(length)
	if start < 0 {
		start = max(0, n+start)
	}
	if stop < 0 {
		stop = n + stop
	}
	stop = min(stop, n-1)
	if start >= n || start > stop {
		return 0, 0, false
	}
	return int(start), int(stop), true
}
