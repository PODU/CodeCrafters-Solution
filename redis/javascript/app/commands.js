"use strict";
// Routes each command to its handler, after the checks that apply to all of
// them: auth, subscribed mode and transactions. Also owns the clients that are
// blocked, and wakes them after every change.

const path = require("path");
const resp = require("./resp");
const rdb = require("./rdb");
const { Aof } = require("./aof");
const { Acl } = require("./commands/acl");
const { Block } = require("./block");
const { Client } = require("./client");
const { PubSub } = require("./commands/pubsub");
const { Replication } = require("./replication");
const { CommandError, WrongArgs, NotInteger } = require("./errors");

/** These change data, so they get copied to replicas and the AOF. */
const WRITES = new Set(["SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD", "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP"]);

const ALLOWED_WHILE_SUBSCRIBED = new Set(["SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET"]);

class Commands {
  constructor(db, config) {
    this.db = db;
    this.config = config;
    this.acl = new Acl();
    this.pubSub = new PubSub();
    this.replication = new Replication(db, config);
    this.handlers = new Map();
    this.aof = null;
    // While replaying the AOF, writes must not be appended to it all over again.
    this.replaying = false;
    /** Blocks still waiting, oldest first. */
    this.blocked = [];

    const context = {
      db,
      config,
      replication: this.replication,
      recordWrite: (command) => this.recordWrite(command),
    };
    for (const area of ["server", "strings", "bitmaps", "lists", "streams", "sortedsets", "geo"]) {
      require(`./commands/${area}`).register(this.handlers, context);
    }
    this.pubSub.register(this.handlers);
    this.acl.register(this.handlers);
    this.replication.register(this.handlers);
  }

  /** Loads the AOF when it's switched on, and the RDB snapshot otherwise. */
  restorePersistedData() {
    if (this.config.appendOnly) {
      const replayer = new Client(null, true);
      this.replaying = true;
      try {
        this.aof = Aof.open(this.config, (command) => this.execute(replayer, command, false));
      } finally {
        this.replaying = false;
      }
    } else {
      rdb.loadFile(path.join(this.config.get("dir"), this.config.get("dbfilename")), this.db);
    }
  }

  loadSnapshot(snapshot) {
    rdb.loadBytes(snapshot, this.db);
  }

  /** The reply to send (a string), null for none, or a Block when the client has to wait. */
  handle(client, args) {
    const name = args[0].toUpperCase();

    if (!client.authenticated && name !== "AUTH") {
      return resp.error("NOAUTH Authentication required.");
    }
    if (client.isSubscribed && !ALLOWED_WHILE_SUBSCRIBED.has(name)) {
      return resp.error(
        `ERR Can't execute '${args[0].toLowerCase()}': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context`
      );
    }

    switch (name) {
      case "MULTI":
        if (client.inTransaction) {
          return resp.error("ERR MULTI calls can not be nested");
        }
        client.queuedCommands = [];
        client.transactionRejected = false;
        return resp.OK;
      case "EXEC":
        return this.exec(client);
      case "DISCARD":
        if (!client.inTransaction) {
          return resp.error("ERR DISCARD without MULTI");
        }
        client.queuedCommands = null;
        client.watchedVersions.clear();
        return resp.OK;
      case "WATCH":
        return this.watch(client, args);
      case "UNWATCH":
        client.watchedVersions.clear();
        return resp.OK;
      default:
        break;
    }

    if (client.inTransaction) {
      if (!this.handlers.has(name)) {
        // Redis refuses the whole transaction once a command in it can't even be queued.
        client.transactionRejected = true;
        return resp.error(`ERR unknown command '${args[0]}'`);
      }
      client.queuedCommands.push(args);
      return resp.simple("QUEUED");
    }
    return this.execute(client, args, true);
  }

  /** Commands from our master: no auth, no transactions, and no replies. */
  executeFromMaster(master, args) {
    this.execute(master, args, false);
    this.serveBlocked();
  }

  disconnected(client) {
    this.pubSub.unsubscribeAll(client);
    this.replication.forget(client);
    if (client.blocked) {
      this.end(client.blocked);
    }
    this.serveBlocked();
  }

  watch(client, args) {
    if (client.inTransaction) {
      return resp.error("ERR WATCH inside MULTI is not allowed");
    }
    if (args.length < 2) {
      return resp.error("ERR wrong number of arguments for 'watch' command");
    }
    for (const key of args.slice(1)) {
      client.watchedVersions.set(key, this.db.version(key));
    }
    return resp.OK;
  }

  exec(client) {
    if (!client.inTransaction) {
      return resp.error("ERR EXEC without MULTI");
    }
    const queued = client.queuedCommands;
    client.queuedCommands = null;
    if (client.transactionRejected) {
      client.watchedVersions.clear();
      return resp.error("EXECABORT Transaction discarded because of previous errors.");
    }

    // Any change to a watched key since WATCH, even setting it back to the
    // same value, means the transaction was built on stale data.
    const stale = [...client.watchedVersions].some(([key, version]) => this.db.version(key) !== version);
    client.watchedVersions.clear();
    if (stale) {
      return resp.NULL_ARRAY;
    }

    const replies = queued.map((command) => {
      const reply = this.execute(client, command, false);
      return reply === null ? resp.NULL_BULK : reply;
    });
    return resp.array(replies);
  }

  /** Runs a single command. Blocking ones only get to block when canBlock is set. */
  execute(client, args, canBlock) {
    const name = args[0].toUpperCase();
    const handler = this.handlers.get(name);
    if (!handler) {
      return resp.error(`ERR unknown command '${args[0]}'`);
    }

    let reply;
    try {
      reply = handler(client, args);
    } catch (e) {
      if (e instanceof CommandError) {
        return resp.error(e.message);
      }
      if (e instanceof WrongArgs) {
        return resp.error(`ERR wrong number of arguments for '${name.toLowerCase()}' command`);
      }
      if (e instanceof NotInteger) {
        return resp.error("ERR value is not an integer or out of range");
      }
      throw e;
    }

    if (reply instanceof Block) {
      reply = this.settle(reply, canBlock);
      if (reply instanceof Block) {
        return reply;
      }
    }
    if (WRITES.has(name) && !resp.isError(reply)) {
      this.recordWrite(args);
    }
    return reply;
  }

  /** The block's answer if it has one already (or can't wait), otherwise the block itself. */
  settle(block, canBlock) {
    const reply = block.attempt();
    if (reply !== null) {
      block.cleanup();
      return reply;
    }
    if (!canBlock || Date.now() >= block.deadline) {
      block.cleanup();
      return block.onTimeout();
    }
    return block;
  }

  /** Parks the client until its block can answer or times out. */
  block(client, block) {
    block.client = client;
    client.blocked = block;
    this.blocked.push(block);
    if (block.deadline !== Infinity) {
      block.timer = setTimeout(() => this.expire(block), Math.max(0, block.deadline - Date.now()));
    }
  }

  expire(block) {
    if (!block.active) {
      return;
    }
    if (Date.now() < block.deadline) {
      // Timers can fire a hair early. Don't give up before the deadline.
      block.timer = setTimeout(() => this.expire(block), block.deadline - Date.now());
      return;
    }
    const reply = block.attempt();
    this.finish(block, reply !== null ? reply : block.onTimeout());
    this.serveBlocked();
  }

  /** Stops a block without replying. */
  end(block) {
    block.active = false;
    clearTimeout(block.timer);
    this.blocked = this.blocked.filter((b) => b !== block);
    block.cleanup();
    if (block.client) {
      block.client.blocked = null;
    }
  }

  finish(block, reply) {
    this.end(block);
    const client = block.client;
    if (reply !== null) {
      client.send(reply);
    }
    // Carry on with whatever the client sent while it was waiting.
    setImmediate(() => client.resume());
  }

  /** After a change, lets each waiting client (longest waiting first) check whether it can go now. */
  serveBlocked() {
    while (this.db.dirty) {
      this.db.dirty = false;
      for (const block of [...this.blocked]) {
        if (!block.active) {
          continue;
        }
        const reply = block.attempt();
        if (reply !== null) {
          this.finish(block, reply);
        }
      }
    }
  }

  recordWrite(command) {
    if (this.replaying) {
      return;
    }
    if (this.aof !== null) {
      this.aof.append(command);
    }
    this.replication.propagate(command);
  }
}

module.exports = { Commands };
