package main

import (
	"encoding/base64"
	"slices"
	"strconv"
	"strings"
)

// The master's side of replication: handshakes, forwarding writes, and WAIT.

const replicationID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

// emptySnapshot is an empty database, sent to every new replica. Taken from real Redis 7.2.
var emptySnapshot = mustDecodeBase64(
	"UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==")

var getAckCommand = bulkArray([]string{"REPLCONF", "GETACK", "*"})

func mustDecodeBase64(text string) []byte {
	data, err := base64.StdEncoding.DecodeString(text)
	if err != nil {
		panic(err)
	}
	return data
}

// replication is guarded by the database lock.
type replication struct {
	isReplica bool
	replicas  []*client

	// How many bytes we've streamed to replicas since starting up.
	offset int64
}

func newReplication(isReplica bool) *replication {
	return &replication{isReplica: isReplica}
}

func (s *server) replicationCommands() map[string]handler {
	return map[string]handler{
		"REPLCONF": s.replconf,
		"PSYNC":    s.psync,
		"WAIT":     s.waitForReplicas,
	}
}

func (r *replication) info() string {
	role := "master"
	if r.isReplica {
		role = "slave"
	}
	return "# Replication\r\n" +
		"role:" + role + "\r\n" +
		"connected_slaves:" + strconv.Itoa(len(r.replicas)) + "\r\n" +
		"master_replid:" + replicationID + "\r\n" +
		"master_repl_offset:" + strconv.FormatInt(r.offset, 10) + "\r\n"
}

func (s *server) replconf(c *client, args []string) []byte {
	if strings.EqualFold(arg(args, 1), "ACK") {
		// A replica answering our GETACK. WAIT might be waiting for exactly this.
		c.acknowledgedOffset = parseInt64(arg(args, 2))
		s.db.notifyAll()
		return nil
	}
	return replyOK // listening-port and capa are only informational
}

// psync always does a full resync: say so, then send the whole (empty) snapshot.
// It's sent from here, under the lock, so no propagated write can overtake it.
func (s *server) psync(c *client, args []string) []byte {
	r := s.replication
	r.replicas = append(r.replicas, c)
	c.send(concat(
		simple("FULLRESYNC "+replicationID+" "+strconv.FormatInt(r.offset, 10)),
		[]byte("$"+strconv.Itoa(len(emptySnapshot))+"\r\n"),
		emptySnapshot))
	return nil
}

func (r *replication) propagate(command []string) {
	if len(r.replicas) == 0 {
		return
	}
	encoded := bulkArray(command)
	for _, replica := range r.replicas {
		replica.send(encoded)
	}
	r.offset += int64(len(encoded))
}

func (r *replication) forget(c *client) {
	r.replicas = slices.DeleteFunc(r.replicas, func(replica *client) bool { return replica == c })
}

// waitForReplicas handles WAIT numreplicas timeout: how many replicas have
// everything we've sent so far?
func (s *server) waitForReplicas(c *client, args []string) []byte {
	r := s.replication
	wanted := parseInt32(arg(args, 1))
	timeoutMillis := parseInt64(arg(args, 2))

	// Nothing's been written yet, so every replica is trivially up to date.
	if r.offset == 0 || len(r.replicas) == 0 {
		return integer(int64(len(r.replicas)))
	}

	target := r.offset
	for _, replica := range r.replicas {
		replica.send(getAckCommand)
	}
	r.offset += int64(len(getAckCommand))

	deadline := nowMillis() + timeoutMillis
	for r.caughtUp(target) < wanted {
		if timeoutMillis == 0 {
			s.db.wait(0)
			continue
		}
		remaining := deadline - nowMillis()
		if remaining <= 0 {
			break
		}
		s.db.wait(remaining)
	}
	return integer(int64(r.caughtUp(target)))
}

func (r *replication) caughtUp(target int64) int {
	count := 0
	for _, replica := range r.replicas {
		if replica.acknowledgedOffset >= target {
			count++
		}
	}
	return count
}

func isGetAck(command []string) bool {
	return len(command) >= 2 &&
		strings.EqualFold(command[0], "REPLCONF") &&
		strings.ToUpper(command[1]) == "GETACK"
}
