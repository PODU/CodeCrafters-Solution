"use strict";
// Lists, including blocking BLPOP.

const resp = require("../resp");
const { Block } = require("../block");
const { CommandError, WrongArgs, arg, parseLong, parseInt32, parseDouble } = require("../errors");

/**
 * Turns Redis-style inclusive start and stop indexes, where negative values
 * count back from the end, into real ones. Null means the range is empty.
 */
function resolveRange(start, stop, length) {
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

function register(handlers, { db, recordWrite }) {
  // Clients blocked in BLPOP, per key, in the order they started waiting.
  // Whoever has waited longest gets the next element.
  const waiting = new Map();

  const list = (key) => db.getTyped(key, "list");

  const removeFirst = (key, items, count) => {
    const taken = items.splice(0, Math.min(count, items.length));
    if (items.length === 0) {
      db.remove(key); // Redis never keeps an empty list around
    } else {
      db.touch(key);
    }
    return taken;
  };

  const push = (args, atFront) => {
    const key = arg(args, 1);
    const values = args.slice(2);
    if (values.length === 0) {
      throw new WrongArgs();
    }
    let items = list(key);
    if (items === null) {
      items = [];
      db.put(key, items);
    }
    for (const value of values) {
      if (atFront) {
        items.unshift(value); // so LPUSH a b c gives c b a, like Redis
      } else {
        items.push(value);
      }
    }
    db.touch(key);
    return resp.integer(items.length);
  };

  handlers.set("RPUSH", (client, args) => push(args, false));
  handlers.set("LPUSH", (client, args) => push(args, true));

  handlers.set("LRANGE", (client, args) => {
    const items = list(arg(args, 1));
    if (items === null) {
      return resp.EMPTY_ARRAY;
    }
    const bounds = resolveRange(parseLong(arg(args, 2)), parseLong(arg(args, 3)), items.length);
    return bounds === null ? resp.EMPTY_ARRAY : resp.bulkArray(items.slice(bounds[0], bounds[1] + 1));
  });

  handlers.set("LLEN", (client, args) => {
    const items = list(arg(args, 1));
    return resp.integer(items === null ? 0 : items.length);
  });

  handlers.set("LPOP", (client, args) => {
    const key = arg(args, 1);
    const items = list(key);
    if (args.length < 3) {
      return resp.bulk(items === null ? null : removeFirst(key, items, 1)[0]);
    }
    const count = parseInt32(args[2]);
    if (count < 0) {
      throw new CommandError("ERR value is out of range, must be positive");
    }
    return items === null ? resp.NULL_ARRAY : resp.bulkArray(removeFirst(key, items, count));
  });

  handlers.set("BLPOP", (client, args) => {
    const keys = args.slice(1, -1);
    if (keys.length === 0) {
      throw new WrongArgs();
    }
    const seconds = parseDouble(args[args.length - 1]);
    if (seconds === null) {
      throw new CommandError("ERR timeout is not a float or out of range");
    }
    if (seconds < 0) {
      throw new CommandError("ERR timeout is negative");
    }

    const ticket = {};
    for (const key of keys) {
      if (!waiting.has(key)) {
        waiting.set(key, []);
      }
      waiting.get(key).push(ticket);
    }
    const deadline =
      seconds === 0 || !Number.isFinite(seconds) ? Infinity : Date.now() + Math.ceil(seconds * 1000);

    return new Block({
      deadline,
      retry: () => {
        for (const key of keys) {
          const items = list(key);
          if (items !== null && waiting.get(key)[0] === ticket) {
            const value = removeFirst(key, items, 1)[0];
            // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
            recordWrite(["LPOP", key]);
            return resp.bulkArray([key, value]);
          }
        }
        return null;
      },
      onTimeout: () => resp.NULL_ARRAY,
      cleanup: () => {
        for (const key of keys) {
          const queue = waiting.get(key);
          if (!queue) {
            continue;
          }
          const left = queue.filter((t) => t !== ticket);
          if (left.length === 0) {
            waiting.delete(key);
          } else {
            waiting.set(key, left);
          }
        }
        // The next client in line may be able to go now.
        db.dirty = true;
      },
    });
  });
}

module.exports = { register, resolveRange };
