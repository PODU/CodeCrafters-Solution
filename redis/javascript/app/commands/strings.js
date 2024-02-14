"use strict";
// Plain string keys, plus the commands that work on any key.

const resp = require("../resp");
const { CommandError, WrongArgs, arg, parseLong, parseBigLong, NotInteger } = require("../errors");

const LONG_MAX = 2n ** 63n - 1n;

function escapeRegex(c) {
  return c.replace(/[.*+?^${}()|[\]\\/-]/g, "\\$&");
}

/** Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape. */
function globToRegex(glob) {
  let regex = "";
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    if (c === "*") {
      regex += ".*";
    } else if (c === "?") {
      regex += ".";
    } else if (c === "[") {
      const close = glob.indexOf("]", i + 1);
      if (close < 0) {
        regex += "\\[";
      } else {
        const set = glob.substring(i + 1, close).replace(/\\/g, "\\\\");
        regex += "[" + (set.startsWith("^") ? "\\" + set : set) + "]";
        i = close;
      }
    } else if (c === "\\") {
      if (i + 1 < glob.length) {
        regex += escapeRegex(glob[++i]);
      }
    } else {
      regex += escapeRegex(c);
    }
  }
  return new RegExp("^(?:" + regex + ")$", "s");
}

function register(handlers, { db }) {
  handlers.set("SET", (client, args) => {
    const key = arg(args, 1);
    let deadline = null;
    for (let i = 3; i < args.length; i++) {
      const option = args[i].toUpperCase();
      if (option === "EX") {
        deadline = Date.now() + parseLong(arg(args, ++i)) * 1000;
      } else if (option === "PX") {
        deadline = Date.now() + parseLong(arg(args, ++i));
      } else {
        throw new CommandError("ERR syntax error");
      }
    }
    db.put(key, arg(args, 2));
    db.expireAt(key, deadline);
    return resp.OK;
  });

  handlers.set("GET", (client, args) => resp.bulk(db.getTyped(arg(args, 1), "string")));

  handlers.set("DEL", (client, args) => {
    if (args.length < 2) {
      throw new WrongArgs();
    }
    let removed = 0;
    for (const key of args.slice(1)) {
      if (db.remove(key)) {
        removed++;
      }
    }
    return resp.integer(removed);
  });

  handlers.set("INCR", (client, args) => {
    const key = arg(args, 1);
    const current = db.getTyped(key, "string");
    let value;
    try {
      value = (current === null ? 0n : parseBigLong(current)) + 1n;
    } catch (e) {
      if (e instanceof NotInteger) {
        throw new CommandError("ERR value is not an integer or out of range");
      }
      throw e;
    }
    if (value > LONG_MAX) {
      throw new CommandError("ERR value is not an integer or out of range");
    }
    db.put(key, value.toString());
    return resp.integer(value);
  });

  handlers.set("TYPE", (client, args) => resp.simple(db.typeOf(arg(args, 1))));

  handlers.set("KEYS", (client, args) => {
    const pattern = globToRegex(arg(args, 1));
    return resp.bulkArray(db.keys().filter((key) => pattern.test(key)));
  });
}

module.exports = { register };
