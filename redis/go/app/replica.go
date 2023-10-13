package main

import (
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"strconv"
)

// replicaLink is the replica's side: connect to the master, do the handshake,
// then apply whatever it sends.
type replicaLink struct {
	masterAddress string
	ourPort       int
	srv           *server
}

// newReplicaLink takes the --replicaof value, "host port".
func newReplicaLink(master string, ourPort int, srv *server) (*replicaLink, error) {
	parts := splitWhitespace(master)
	if len(parts) < 2 {
		return nil, fmt.Errorf("--replicaof wants \"host port\", got %q", master)
	}
	if _, err := strconv.Atoi(parts[1]); err != nil {
		return nil, fmt.Errorf("bad master port %q", parts[1])
	}
	return &replicaLink{net.JoinHostPort(parts[0], parts[1]), ourPort, srv}, nil
}

func (l *replicaLink) run() {
	if err := l.follow(); err != nil {
		log.Printf("Lost the connection to the master: %v", err)
	}
}

func (l *replicaLink) follow() error {
	conn, err := net.Dial("tcp", l.masterAddress)
	if err != nil {
		return err
	}
	defer conn.Close()
	reader := newRespReader(conn)

	// Each step waits for the master's answer before moving on.
	steps := [][]string{
		{"PING"},
		{"REPLCONF", "listening-port", strconv.Itoa(l.ourPort)},
		{"REPLCONF", "capa", "psync2"},
		{"PSYNC", "?", "-1"}, // answered with +FULLRESYNC <id> <offset>
	}
	for _, step := range steps {
		if _, err := conn.Write(bulkArray(step)); err != nil {
			return err
		}
		if _, err := reader.readLine(); err != nil {
			return err
		}
	}
	snapshot, err := reader.readSnapshot()
	if err != nil {
		return err
	}
	if err := l.srv.loadSnapshot(snapshot); err != nil {
		return err
	}
	return l.applyCommands(newClient(conn, true), reader)
}

// applyCommands applies the master's stream of writes without replying, except
// to GETACK, which asks how many bytes we've processed so far.
func (l *replicaLink) applyCommands(master *client, reader *respReader) error {
	var processed int64
	for {
		before := reader.bytesRead
		command, err := reader.readCommand()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		if isGetAck(command) {
			// The answer leaves out this GETACK itself, which is still being processed.
			master.send(bulkArray([]string{"REPLCONF", "ACK", strconv.FormatInt(processed, 10)}))
		} else if len(command) > 0 {
			l.srv.executeFromMaster(master, command)
		}
		processed += reader.bytesRead - before
	}
}
