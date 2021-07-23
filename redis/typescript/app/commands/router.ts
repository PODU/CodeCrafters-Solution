import * as path from "node:path";
import { Args } from "../args.ts";
import { Aof } from "../aof.ts";
import { Blocked, Waiters } from "../blocking.ts";
import { Client } from "../client.ts";
import type { Config } from "../config.ts";
import { Database } from "../database.ts";
import { ArityError, CommandError, NumberFormatError } from "../errors.ts";
import * as rdb from "../rdb.ts";
import * as resp from "../resp.ts";
import { Acl } from "./acl.ts";
import { registerBitmaps } from "./bitmaps.ts";
import { registerGeo } from "./geo.ts";
import { registerLists } from "./lists.ts";
import { PubSub } from "./pubsub.ts";
import { Replication } from "./replication.ts";
import { registerServer } from "./server.ts";
import { registerSortedSets } from "./sortedSets.ts";
import { registerStreams } from "./streams.ts";
import { registerStrings } from "./strings.ts";
import type { Handlers, Reply } from "./types.ts";

/** These change data, so they get copied to replicas and the AOF. */
const WRITES = new Set([
  "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD",
  "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP",
]);

const ALLOWED_WHILE_SUBSCRIBED = new Set([
  "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET",
]);

/** Routes each command to its handler, after the checks that apply to all of them. */
export class Commands {
  readonly db = new Database();
  readonly config: Config;
  readonly acl = new Acl();
  readonly replication: Replication;
  readonly waiters: Waiters;
  private readonly pubSub = new PubSub();
  private readonly handlers: Handlers = new Map();
  private aof: Aof | null = null;

  // While replaying the AOF, writes must not be appended to it all over again.
  private replaying = false;

  constructor(config: Config) {
    this.config = config;
    this.replication = new Replication(config.replicaOf !== undefined);
    this.waiters = new Waiters((error) => errorReply(error, ""));
    const writeLog = (command: readonly Buffer[]): void => this.recordWrite(command);

    registerServer(this.handlers, config, this.replication);
    registerStrings(this.handlers, this.db);
    registerBitmaps(this.handlers, this.db);
    registerLists(this.handlers, this.db, this.waiters, writeLog);
    registerStreams(this.handlers, this.db);
    registerSortedSets(this.handlers, this.db);
    registerGeo(this.handlers, this.db);
    this.pubSub.register(this.handlers);
    this.acl.register(this.handlers);
    this.replication.register(this.handlers);
  }

  /** Loads the AOF when it's switched on, and the RDB snapshot otherwise. */
  restorePersistedData(): void {
    if (this.config.appendOnly) {
      const replayer = new Client(null, true);
      this.replaying = true;
      try {
        this.aof = Aof.open(this.config, (command) => {
          settle(this.execute(replayer, new Args(command)));
        });
      } finally {
        this.replaying = false;
      }
    } else {
      rdb.loadFile(path.join(this.config.require("dir"), this.config.require("dbfilename")), this.db);
    }
  }

  loadSnapshot(snapshot: Buffer): void {
    rdb.load(snapshot, this.db);
  }

  /** A command from a client. Gives the reply, null for none, or Blocked when it has to wait. */
  handle(client: Client, args: Args): Reply {
    const name = args.name;

    if (!client.authenticated && name !== "AUTH") {
      return resp.error("NOAUTH Authentication required.");
    }
    if (client.isSubscribed && !ALLOWED_WHILE_SUBSCRIBED.has(name)) {
      return resp.error(
        `ERR Can't execute '${args.str(0).toLowerCase()}': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context`,
      );
    }

    switch (name) {
      case "MULTI":
        if (client.inTransaction) {
          return resp.error("ERR MULTI calls can not be nested");
        }
        client.queued = [];
        client.transactionRejected = false;
        return resp.OK;
      case "EXEC":
        return this.exec(client);
      case "DISCARD":
        if (!client.inTransaction) {
          return resp.error("ERR DISCARD without MULTI");
        }
        client.queued = null;
        client.watched.clear();
        return resp.OK;
      case "WATCH":
        return this.watch(client, args);
      case "UNWATCH":
        client.watched.clear();
        return resp.OK;
    }

    if (client.queued !== null) {
      if (!this.handlers.has(name)) {
        // Redis refuses the whole transaction once a command in it can't even be queued.
        client.transactionRejected = true;
        return resp.error(`ERR unknown command '${args.str(0)}'`);
      }
      client.queued.push(args);
      return resp.simple("QUEUED");
    }
    return this.execute(client, args);
  }

  /** Commands from our master: no auth, no transactions, and nobody hears the reply. */
  executeFromMaster(master: Client, args: Args): void {
    settle(this.execute(master, args));
  }

  disconnected(client: Client): void {
    this.waiters.cancel(client);
    this.pubSub.unsubscribeAll(client);
    this.replication.forget(client);
  }

  private watch(client: Client, args: Args): Buffer {
    if (client.inTransaction) {
      return resp.error("ERR WATCH inside MULTI is not allowed");
    }
    if (args.length < 2) {
      return resp.error("ERR wrong number of arguments for 'watch' command");
    }
    for (const key of args.strsFrom(1)) {
      client.watched.set(key, this.db.version(key));
    }
    return resp.OK;
  }

  private exec(client: Client): Buffer {
    const queued = client.queued;
    if (queued === null) {
      return resp.error("ERR EXEC without MULTI");
    }
    client.queued = null;
    if (client.transactionRejected) {
      client.watched.clear();
      return resp.error("EXECABORT Transaction discarded because of previous errors.");
    }

    // Any change to a watched key since WATCH, even setting it back to the
    // same value, means the transaction was built on stale data.
    const stale = [...client.watched].some(([key, version]) => this.db.version(key) !== version);
    client.watched.clear();
    if (stale) {
      return resp.NULL_ARRAY;
    }
    // Nothing inside a transaction gets to block: it answers as if it timed out.
    return resp.array(queued.map((command) => settle(this.execute(client, command)) ?? resp.NULL_BULK));
  }

  private execute(client: Client, args: Args): Reply {
    const handler = this.handlers.get(args.name);
    if (handler === undefined) {
      return resp.error(`ERR unknown command '${args.str(0)}'`);
    }

    let reply: Reply;
    try {
      reply = handler(client, args);
    } catch (error) {
      return errorReply(error, args.name);
    }

    if (WRITES.has(args.name) && !(reply instanceof Blocked) && !resp.isError(reply)) {
      this.recordWrite(args.raw);
    }
    return reply;
  }

  private recordWrite(command: readonly Buffer[]): void {
    if (this.replaying) {
      return;
    }
    this.aof?.append(command);
    this.replication.propagate(command);
  }
}

/** A Blocked reply where waiting isn't possible becomes its timed-out answer. */
function settle(reply: Reply): Buffer | null {
  return reply instanceof Blocked ? reply.timedOut() : reply;
}

/** Turns an error thrown by a handler into the reply for it. Anything unexpected is rethrown. */
function errorReply(error: unknown, name: string): Buffer {
  if (error instanceof CommandError) {
    return resp.error(error.message);
  }
  if (error instanceof ArityError) {
    return resp.error(`ERR wrong number of arguments for '${name.toLowerCase()}' command`);
  }
  if (error instanceof NumberFormatError) {
    return resp.error("ERR value is not an integer or out of range");
  }
  throw error;
}
