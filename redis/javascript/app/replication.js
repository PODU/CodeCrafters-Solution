"use strict";
// The master's side of replication: handshakes, forwarding writes, and WAIT.

const resp = require("./resp");
const { Block } = require("./block");
const { arg, parseLong, parseInt32 } = require("./errors");

const REPLICATION_ID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb";

// A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
const EMPTY_SNAPSHOT = Buffer.from(
  "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==",
  "base64"
).toString("latin1");

const GET_ACK = resp.bulkArray(["REPLCONF", "GETACK", "*"]);

class Replication {
  constructor(db, config) {
    this.db = db;
    this.isReplica = config.replicaOf !== null;
    this.replicas = [];
    /** How many bytes we've streamed to replicas since starting up. */
    this.offset = 0;
  }

  register(handlers) {
    handlers.set("REPLCONF", (client, args) => this.replconf(client, args));
    handlers.set("PSYNC", (client) => this.psync(client));
    handlers.set("WAIT", (client, args) => this.waitForReplicas(client, args));
  }

  info() {
    return (
      "# Replication\r\n" +
      `role:${this.isReplica ? "slave" : "master"}\r\n` +
      `connected_slaves:${this.replicas.length}\r\n` +
      `master_replid:${REPLICATION_ID}\r\n` +
      `master_repl_offset:${this.offset}\r\n`
    );
  }

  replconf(client, args) {
    if (arg(args, 1).toUpperCase() === "ACK") {
      // A replica answering our GETACK. WAIT might be waiting for exactly this.
      client.acknowledgedOffset = parseLong(arg(args, 2));
      this.db.dirty = true;
      return null;
    }
    return resp.OK; // listening-port and capa are only informational
  }

  /** We always do a full resync: say so, then send the whole (empty) snapshot, with no \r\n after it. */
  psync(client) {
    this.replicas.push(client);
    return (
      resp.simple(`FULLRESYNC ${REPLICATION_ID} ${this.offset}`) + `$${EMPTY_SNAPSHOT.length}\r\n` + EMPTY_SNAPSHOT
    );
  }

  propagate(command) {
    if (this.replicas.length === 0) {
      return;
    }
    const encoded = resp.bulkArray(command);
    for (const replica of this.replicas) {
      replica.send(encoded);
    }
    this.offset += encoded.length;
  }

  forget(client) {
    this.replicas = this.replicas.filter((replica) => replica !== client);
  }

  caughtUp(target) {
    return this.replicas.filter((replica) => replica.acknowledgedOffset >= target).length;
  }

  /** WAIT numreplicas timeout: how many replicas have everything we've sent so far? */
  waitForReplicas(client, args) {
    const wanted = parseInt32(arg(args, 1));
    const timeoutMillis = parseLong(arg(args, 2));

    // Nothing's been written yet, so every replica is trivially up to date.
    if (this.offset === 0 || this.replicas.length === 0) {
      return resp.integer(this.replicas.length);
    }

    const target = this.offset;
    for (const replica of this.replicas) {
      replica.send(GET_ACK);
    }
    this.offset += GET_ACK.length;

    return new Block({
      deadline: timeoutMillis === 0 ? Infinity : Date.now() + timeoutMillis,
      retry: () => {
        const count = this.caughtUp(target);
        return count >= wanted ? resp.integer(count) : null;
      },
      onTimeout: () => resp.integer(this.caughtUp(target)),
    });
  }
}

function isGetAck(command) {
  return command.length >= 2 && command[0].toUpperCase() === "REPLCONF" && command[1].toUpperCase() === "GETACK";
}

module.exports = { Replication, isGetAck };
