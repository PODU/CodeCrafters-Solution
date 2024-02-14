"use strict";
// Streams: XADD, XRANGE and (blocking) XREAD.

const resp = require("../resp");
const { Block } = require("../block");
const { Stream, StreamId, LONG_MAX } = require("../stream");
const { CommandError, WrongArgs, arg, parseLong } = require("../errors");

function parsePart(text) {
  if (/^[+-]?[0-9]+$/.test(text)) {
    const value = BigInt(text);
    if (value >= 0n && value <= LONG_MAX) {
      return value;
    }
  }
  throw new CommandError("ERR Invalid stream ID specified as stream command argument");
}

/** Handles the three ways to give an ID: 5-3, 5-* and *. */
function nextId(requested, last) {
  let id;
  if (requested === "*") {
    const now = BigInt(Date.now());
    const millis = now > last.millis ? now : last.millis;
    id = new StreamId(millis, millis === last.millis ? last.sequence + 1n : 0n);
  } else {
    const dash = requested.indexOf("-");
    const millis = parsePart(dash < 0 ? requested : requested.substring(0, dash));
    const sequence = dash < 0 ? "0" : requested.substring(dash + 1);
    if (sequence === "*") {
      // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
      const next = millis === last.millis ? last.sequence + 1n : millis === 0n ? 1n : 0n;
      id = new StreamId(millis, next);
    } else {
      id = new StreamId(millis, parsePart(sequence));
    }
  }

  if (id.compareTo(StreamId.ZERO) === 0) {
    throw new CommandError("ERR The ID specified in XADD must be greater than 0-0");
  }
  if (id.compareTo(last) <= 0) {
    throw new CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item");
  }
  return id;
}

/** Range ends: - and + for the very start and end, and a bare time means all of its sequences. */
function parseBound(text, isEnd) {
  if (text === "-") {
    return StreamId.ZERO;
  }
  if (text === "+") {
    return StreamId.MAX;
  }
  const dash = text.indexOf("-");
  if (dash < 0) {
    return new StreamId(parsePart(text), isEnd ? LONG_MAX : 0n);
  }
  return new StreamId(parsePart(text.substring(0, dash)), parsePart(text.substring(dash + 1)));
}

function encode(entry) {
  return resp.array([resp.bulk(entry.id.toString()), resp.bulkArray(entry.fields)]);
}

function register(handlers, { db }) {
  const stream = (key) => db.getTyped(key, "stream");

  handlers.set("XADD", (client, args) => {
    const key = arg(args, 1);
    const fields = args.slice(3);
    if (fields.length === 0 || fields.length % 2 !== 0) {
      throw new WrongArgs();
    }
    let target = stream(key);
    // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    const id = nextId(args[2], target === null ? StreamId.ZERO : target.lastId);
    if (target === null) {
      target = new Stream();
      db.put(key, target);
    }
    target.entries.push({ id, fields });
    target.lastId = id;
    db.touch(key);
    return resp.bulk(id.toString());
  });

  handlers.set("XRANGE", (client, args) => {
    const target = stream(arg(args, 1));
    const start = parseBound(arg(args, 2), false);
    const end = parseBound(arg(args, 3), true);
    if (target === null) {
      return resp.EMPTY_ARRAY;
    }
    const matches = target.entries
      .filter((entry) => entry.id.compareTo(start) >= 0 && entry.id.compareTo(end) <= 0)
      .map(encode);
    return resp.array(matches);
  });

  const newEntries = (keys, after) => {
    const result = [];
    keys.forEach((key, i) => {
      const target = stream(key);
      if (target === null) {
        return;
      }
      const entries = target.entries.filter((entry) => entry.id.compareTo(after[i]) > 0).map(encode);
      if (entries.length > 0) {
        result.push(resp.array([resp.bulk(key), resp.array(entries)]));
      }
    });
    return result;
  };

  /** XREAD [BLOCK ms] [COUNT n] STREAMS key1 key2 ... id1 id2 ... */
  handlers.set("XREAD", (client, args) => {
    let blockMillis = null;
    let streamsAt = -1;
    for (let i = 1; i < args.length && streamsAt < 0; i++) {
      const option = args[i].toUpperCase();
      if (option === "BLOCK") {
        blockMillis = parseLong(arg(args, ++i));
      } else if (option === "COUNT") {
        i++; // accepted, but we always return everything
      } else if (option === "STREAMS") {
        streamsAt = i;
      } else {
        throw new CommandError("ERR syntax error");
      }
    }
    const remaining = args.length - streamsAt - 1;
    if (streamsAt < 0 || remaining === 0 || remaining % 2 !== 0) {
      throw new CommandError(
        "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified."
      );
    }

    const count = remaining / 2;
    const keys = args.slice(streamsAt + 1, streamsAt + 1 + count);
    const after = keys.map((key, i) => {
      const id = args[streamsAt + 1 + count + i];
      if (id === "$") {
        // $ means "only what arrives from now on", so pin it to today's last ID.
        const target = stream(key);
        return target === null ? StreamId.ZERO : target.lastId;
      }
      return parseBound(id, false);
    });

    if (blockMillis === null) {
      const found = newEntries(keys, after);
      return found.length > 0 ? resp.array(found) : resp.NULL_ARRAY;
    }
    return new Block({
      deadline: blockMillis === 0 ? Infinity : Date.now() + blockMillis,
      retry: () => {
        const found = newEntries(keys, after);
        return found.length > 0 ? resp.array(found) : null;
      },
      onTimeout: () => resp.NULL_ARRAY,
    });
  });
}

module.exports = { register };
