package main

import (
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"path/filepath"
	"strconv"
)

// server ties everything together: the keyspace, the command table, and the
// state behind pub/sub, ACLs, replication, blocking pops and the AOF.
type server struct {
	db          *database
	config      *config
	handlers    map[string]handler
	acl         *acl
	pubsub      *pubSub
	replication *replication
	aof         *aof

	// Clients blocked in BLPOP, per key, in the order they started waiting.
	// Whoever has waited longest gets the next element.
	waiting map[string][]*popTicket

	// While replaying the AOF, writes must not be appended to it all over again.
	replaying bool
}

func newServer(cfg *config) *server {
	_, isReplica := cfg.replicaOf()
	s := &server{
		db:          newDatabase(),
		config:      cfg,
		acl:         newACL(),
		pubsub:      newPubSub(),
		replication: newReplication(isReplica),
		waiting:     map[string][]*popTicket{},
	}
	s.handlers = s.commandTable()
	return s
}

// restorePersistedData loads the AOF when it's switched on, and the RDB snapshot otherwise.
func (s *server) restorePersistedData() error {
	if s.config.appendOnly() {
		replayer := newClient(nil, true)
		s.replaying = true
		defer func() { s.replaying = false }()
		f, err := openAOF(s.config, func(command []string) {
			s.db.mu.Lock()
			defer s.db.mu.Unlock()
			s.execute(replayer, command)
		})
		if err != nil {
			return err
		}
		s.aof = f
		return nil
	}
	dir, _ := s.config.get("dir")
	name, _ := s.config.get("dbfilename")
	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	return loadRDBFile(filepath.Join(dir, name), s.db)
}

func (s *server) loadSnapshot(snapshot []byte) error {
	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	return loadRDB(snapshot, s.db)
}

func (s *server) run() error {
	port, err := s.config.port()
	if err != nil {
		return fmt.Errorf("bad port: %w", err)
	}
	listener, err := net.Listen("tcp", ":"+strconv.Itoa(port))
	if err != nil {
		return fmt.Errorf("failed to bind to port %d: %w", port, err)
	}
	defer listener.Close()

	if master, ok := s.config.replicaOf(); ok {
		link, err := newReplicaLink(master, port, s)
		if err != nil {
			return err
		}
		go link.run()
	}

	for {
		conn, err := listener.Accept()
		if err != nil {
			return fmt.Errorf("accept: %w", err)
		}
		go s.serve(conn)
	}
}

func (s *server) serve(conn net.Conn) {
	defer conn.Close()
	if tcp, ok := conn.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
	}

	s.db.mu.Lock()
	c := newClient(conn, s.acl.passwordlessLogin())
	s.db.mu.Unlock()
	defer s.disconnected(c)
	defer func() {
		// A bug in one command shouldn't take the whole server down.
		if r := recover(); r != nil {
			log.Printf("connection dropped after panic: %v", r)
		}
	}()

	reader := newRespReader(conn)
	for {
		command, err := reader.readCommand()
		if err != nil {
			// A client vanishing mid-command is routine. Just let it go.
			if !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
				log.Printf("closing connection: %v", err)
			}
			return
		}
		if len(command) == 0 {
			continue
		}
		if reply := s.handle(c, command); reply != nil {
			c.send(reply)
		}
	}
}

func (s *server) disconnected(c *client) {
	s.db.mu.Lock()
	defer s.db.mu.Unlock()
	s.pubsub.unsubscribeAll(c)
	s.replication.forget(c)
}
