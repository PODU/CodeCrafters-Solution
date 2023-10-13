package main

import "strconv"

// Replies in the Redis wire format. Go strings are plain byte sequences, so
// whatever bytes a client sends come back out untouched.

var (
	replyOK         = simple("OK")
	replyNullBulk   = []byte("$-1\r\n")
	replyNullArray  = []byte("*-1\r\n")
	replyEmptyArray = []byte("*0\r\n")
)

func simple(text string) []byte {
	return []byte("+" + text + "\r\n")
}

func errorReply(message string) []byte {
	return []byte("-" + message + "\r\n")
}

func integer(value int64) []byte {
	return []byte(":" + strconv.FormatInt(value, 10) + "\r\n")
}

func bulk(text string) []byte {
	out := make([]byte, 0, len(text)+16)
	out = append(out, '$')
	out = strconv.AppendInt(out, int64(len(text)), 10)
	out = append(out, "\r\n"...)
	out = append(out, text...)
	return append(out, "\r\n"...)
}

func array(items [][]byte) []byte {
	out := []byte("*" + strconv.Itoa(len(items)) + "\r\n")
	for _, item := range items {
		out = append(out, item...)
	}
	return out
}

// bulkArray is an array of bulk strings, which is also exactly how a command
// looks on the wire.
func bulkArray(items []string) []byte {
	encoded := make([][]byte, len(items))
	for i, item := range items {
		encoded[i] = bulk(item)
	}
	return array(encoded)
}

func concat(parts ...[]byte) []byte {
	var out []byte
	for _, part := range parts {
		out = append(out, part...)
	}
	return out
}

func isError(reply []byte) bool {
	return len(reply) > 0 && reply[0] == '-'
}
