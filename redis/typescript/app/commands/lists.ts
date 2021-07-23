import type { Args } from "../args.ts";
import { Blocked, type Waiters } from "../blocking.ts";
import type { Database } from "../database.ts";
import { ArityError, CommandError, NumberFormatError } from "../errors.ts";
import { parseDouble, parseInt32, parseLong } from "../numbers.ts";
import * as resp from "../resp.ts";
import type { Handlers, WriteLog } from "./types.ts";

export function registerLists(handlers: Handlers, db: Database, waiters: Waiters, writeLog: WriteLog): void {
  handlers.set("RPUSH", (_client, args) => push(db, args, false));
  handlers.set("LPUSH", (_client, args) => push(db, args, true));
  handlers.set("LRANGE", (_client, args) => {
    const list = db.getList(args.str(1));
    if (list === undefined) {
      return resp.EMPTY_ARRAY;
    }
    const bounds = resolveRange(parseLong(args.str(2)), parseLong(args.str(3)), list.length);
    return bounds === null ? resp.EMPTY_ARRAY : resp.bulkArray(list.slice(bounds[0], bounds[1] + 1));
  });
  handlers.set("LLEN", (_client, args) => resp.integer(db.getList(args.str(1))?.length ?? 0));
  handlers.set("LPOP", (_client, args) => pop(db, args));
  handlers.set("BLPOP", (_client, args) => blockingPop(db, waiters, writeLog, args));
}

function push(db: Database, args: Args, atFront: boolean): Buffer {
  const key = args.str(1);
  const values = args.bufsFrom(2);
  if (values.length === 0) {
    throw new ArityError();
  }
  let list = db.getList(key);
  if (list === undefined) {
    list = [];
    db.put(key, list);
  }
  if (atFront) {
    list.unshift(...values.reverse()); // so LPUSH a b c gives c b a, like Redis
  } else {
    list.push(...values);
  }
  db.touch(key);
  return resp.integer(list.length);
}

function pop(db: Database, args: Args): Buffer {
  const key = args.str(1);
  const list = db.getList(key);
  if (args.length < 3) {
    return resp.bulk(list === undefined ? null : removeFirst(db, key, list, 1)[0]);
  }
  const count = parseInt32(args.str(2));
  if (count < 0) {
    throw new CommandError("ERR value is out of range, must be positive");
  }
  return list === undefined ? resp.NULL_ARRAY : resp.bulkArray(removeFirst(db, key, list, count));
}

/** BLPOP key [key ...] timeout. Whoever has waited longest gets the next element. */
function blockingPop(db: Database, waiters: Waiters, writeLog: WriteLog, args: Args): Buffer | Blocked {
  const keys = args.strsFrom(1).slice(0, -1);
  if (keys.length === 0) {
    throw new ArityError();
  }
  let seconds: number;
  try {
    seconds = parseDouble(args.str(args.length - 1));
  } catch (error) {
    if (error instanceof NumberFormatError) {
      throw new CommandError("ERR timeout is not a float or out of range");
    }
    throw error;
  }
  if (seconds < 0) {
    throw new CommandError("ERR timeout is negative");
  }

  const take = (newcomer: boolean): Buffer | null => {
    for (const key of keys) {
      const list = db.getList(key);
      // Someone already waiting on this key is ahead of a newcomer in the queue.
      if (list !== undefined && !(newcomer && waiters.waitingOn(key))) {
        const value = removeFirst(db, key, list, 1)[0]!;
        // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
        writeLog([resp.bytes("LPOP"), resp.bytes(key)]);
        return resp.bulkArray([key, value]);
      }
    }
    return null;
  };

  const now = take(true);
  if (now !== null) {
    return now;
  }
  const timeoutMs = seconds === 0 || seconds === Infinity ? null : Math.ceil(seconds * 1000) || 0;
  return new Blocked(() => take(false), () => resp.NULL_ARRAY, timeoutMs, keys);
}

function removeFirst(db: Database, key: string, list: Buffer[], count: number): Buffer[] {
  const taken = list.splice(0, Math.min(count, list.length));
  if (list.length === 0) {
    db.remove(key); // Redis never keeps an empty list around
  } else {
    db.touch(key);
  }
  return taken;
}

/**
 * Turns Redis-style inclusive start and stop indexes, where negative values count
 * back from the end, into real ones. Null means the range is empty.
 */
export function resolveRange(start: number, stop: number, length: number): [number, number] | null {
  if (start < 0) {
    start = Math.max(0, length + start);
  }
  if (stop < 0) {
    stop = length + stop;
  }
  stop = Math.min(stop, length - 1);
  if (start >= length || start > stop) {
    return null;
  }
  return [start, stop];
}
