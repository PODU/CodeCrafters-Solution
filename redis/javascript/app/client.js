"use strict";
// Everything we track about one connection.

class Client {
  /** socket can be null for internal work like replaying the AOF, where nobody's listening. */
  constructor(socket, authenticated) {
    this.socket = socket;
    this.authenticated = authenticated;
    this.username = "default";

    /** Commands waiting for EXEC. Null when we're not inside MULTI. */
    this.queuedCommands = null;
    /** Set when something sent during MULTI couldn't be queued, which dooms the EXEC. */
    this.transactionRejected = false;
    /** Key to the version it had when WATCH was called. */
    this.watchedVersions = new Map();

    this.channels = new Set();

    /** For a replica connected to us: how far into our stream it says it has got. */
    this.acknowledgedOffset = 0;

    /** The Block this client is waiting in (BLPOP, XREAD BLOCK, WAIT), or null. */
    this.blocked = null;
    /** Called once a block ends, to carry on with any commands that arrived meanwhile. */
    this.resume = () => {};
  }

  get inTransaction() {
    return this.queuedCommands !== null;
  }

  get isSubscribed() {
    return this.channels.size > 0;
  }

  send(reply) {
    if (this.socket && !this.socket.destroyed) {
      this.socket.write(reply, "latin1");
    }
  }
}

module.exports = { Client };
