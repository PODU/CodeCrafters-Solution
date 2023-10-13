package main

import (
	"net"
	"slices"
	"sync"
)

type client struct {
	conn    net.Conn // nil for internal work like replaying the AOF, where nobody's listening
	writeMu sync.Mutex

	authenticated bool
	username      string

	// Commands waiting for EXEC, while inTransaction.
	inTransaction  bool
	queuedCommands [][]string
	// Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
	transactionRejected bool

	// Key to the version it had when WATCH was called.
	watchedVersions map[string]int64

	// Channels in the order they were subscribed to. Guarded by the database lock.
	channels []string

	// For a replica connected to us: how far into our stream it says it has got.
	// Guarded by the database lock.
	acknowledgedOffset int64
}

func newClient(conn net.Conn, authenticated bool) *client {
	return &client{
		conn:            conn,
		authenticated:   authenticated,
		username:        "default",
		watchedVersions: map[string]int64{},
	}
}

func (c *client) isSubscribed() bool {
	return len(c.channels) > 0
}

func (c *client) subscribedTo(channel string) bool {
	return slices.Contains(c.channels, channel)
}

// send is safe to call from other connections too, which happens when they
// PUBLISH to a channel we're in or when we're a replica receiving their writes.
func (c *client) send(data []byte) {
	if c.conn == nil {
		return
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	// On failure the reading side will notice the broken connection and clean up.
	_, _ = c.conn.Write(data)
}
