import type { Args } from "../args.ts";
import { Blocked } from "../blocking.ts";
import type { Database } from "../database.ts";
import { ArityError, CommandError } from "../errors.ts";
import { parseBigLong, parseLong } from "../numbers.ts";
import * as resp from "../resp.ts";
import { MAX_ID, Stream, ZERO_ID, compareIds, formatId, type StreamEntry, type StreamId } from "../stream.ts";
import type { Handlers } from "./types.ts";

export function registerStreams(handlers: Handlers, db: Database): void {
  handlers.set("XADD", (_client, args) => add(db, args));
  handlers.set("XRANGE", (_client, args) => range(db, args));
  handlers.set("XREAD", (_client, args) => read(db, args));
}

function add(db: Database, args: Args): Buffer {
  const key = args.str(1);
  const fields = args.bufsFrom(3);
  if (fields.length === 0 || fields.length % 2 !== 0) {
    throw new ArityError();
  }
  let stream = db.getStream(key);
  // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
  const id = nextId(args.str(2), stream?.lastId ?? ZERO_ID);
  if (stream === undefined) {
    stream = new Stream();
    db.put(key, stream);
  }
  stream.entries.push({ id, fields });
  stream.lastId = id;
  db.touch(key);
  return resp.bulk(formatId(id));
}

/** Handles the three ways to give an ID: 5-3, 5-* and *. */
function nextId(requested: string, last: StreamId): StreamId {
  let id: StreamId;
  if (requested === "*") {
    const now = BigInt(Date.now());
    const millis = now > last.millis ? now : last.millis;
    id = { millis, sequence: millis === last.millis ? last.sequence + 1n : 0n };
  } else {
    const dash = requested.indexOf("-");
    const millis = parsePart(dash < 0 ? requested : requested.slice(0, dash));
    const sequence = dash < 0 ? "0" : requested.slice(dash + 1);
    if (sequence === "*") {
      // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
      const next = millis === last.millis ? last.sequence + 1n : millis === 0n ? 1n : 0n;
      id = { millis, sequence: next };
    } else {
      id = { millis, sequence: parsePart(sequence) };
    }
  }

  if (compareIds(id, ZERO_ID) === 0) {
    throw new CommandError("ERR The ID specified in XADD must be greater than 0-0");
  }
  if (compareIds(id, last) <= 0) {
    throw new CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item");
  }
  return id;
}

function range(db: Database, args: Args): Buffer {
  const stream = db.getStream(args.str(1));
  const start = parseBound(args.str(2), false);
  const end = parseBound(args.str(3), true);
  if (stream === undefined) {
    return resp.EMPTY_ARRAY;
  }
  const matches = stream.entries.filter(
    (entry) => compareIds(entry.id, start) >= 0 && compareIds(entry.id, end) <= 0,
  );
  return resp.array(matches.map(encode));
}

/** XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ... */
function read(db: Database, args: Args): Buffer | Blocked {
  let blockMillis: number | null = null;
  let streamsAt = -1;
  for (let i = 1; i < args.length && streamsAt < 0; i++) {
    switch (args.str(i).toUpperCase()) {
      case "BLOCK":
        blockMillis = parseLong(args.str(++i));
        break;
      case "COUNT":
        i++; // accepted, but we always return everything
        break;
      case "STREAMS":
        streamsAt = i;
        break;
      default:
        throw new CommandError("ERR syntax error");
    }
  }
  const remaining = args.length - streamsAt - 1;
  if (streamsAt < 0 || remaining === 0 || remaining % 2 !== 0) {
    throw new CommandError(
      "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.",
    );
  }

  const count = remaining / 2;
  const keys = args.strsFrom(streamsAt + 1).slice(0, count);
  const after = keys.map((key, i): StreamId => {
    const id = args.str(streamsAt + 1 + count + i);
    // $ means "only what arrives from now on", so pin it to today's last ID.
    return id === "$" ? (db.getStream(key)?.lastId ?? ZERO_ID) : parseBound(id, false);
  });

  const attempt = (): Buffer | null => {
    const found = newEntries(db, keys, after);
    return found.length > 0 ? resp.array(found) : null;
  };
  const now = attempt();
  if (now !== null || blockMillis === null || blockMillis < 0) {
    return now ?? resp.NULL_ARRAY;
  }
  return new Blocked(attempt, () => resp.NULL_ARRAY, blockMillis === 0 ? null : blockMillis);
}

function newEntries(db: Database, keys: readonly string[], after: readonly StreamId[]): Buffer[] {
  const result: Buffer[] = [];
  keys.forEach((key, i) => {
    const stream = db.getStream(key);
    if (stream === undefined) {
      return;
    }
    const entries = stream.entries.filter((entry) => compareIds(entry.id, after[i]!) > 0);
    if (entries.length > 0) {
      result.push(resp.array([resp.bulk(key), resp.array(entries.map(encode))]));
    }
  });
  return result;
}

/** Range ends: - and + for the very start and end, and a bare time means all of its sequences. */
function parseBound(text: string, isEnd: boolean): StreamId {
  if (text === "-") {
    return ZERO_ID;
  }
  if (text === "+") {
    return MAX_ID;
  }
  const dash = text.indexOf("-");
  if (dash < 0) {
    return { millis: parsePart(text), sequence: isEnd ? MAX_ID.sequence : 0n };
  }
  return { millis: parsePart(text.slice(0, dash)), sequence: parsePart(text.slice(dash + 1)) };
}

function parsePart(text: string): bigint {
  try {
    const value = parseBigLong(text);
    if (value >= 0n) {
      return value;
    }
  } catch {
    // falls through to the error below
  }
  throw new CommandError("ERR Invalid stream ID specified as stream command argument");
}

function encode(entry: StreamEntry): Buffer {
  return resp.array([resp.bulk(formatId(entry.id)), resp.bulkArray(entry.fields)]);
}
