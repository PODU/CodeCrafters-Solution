"use strict";

const resp = require("../resp");
const { SortedSet } = require("../sortedset");
const { formatNumber } = require("../numbers");
const { resolveRange } = require("./lists");
const { CommandError, WrongArgs, arg, parseLong, parseDouble } = require("../errors");

function parseScore(text) {
  switch (text.toLowerCase()) {
    case "inf":
    case "+inf":
      return Infinity;
    case "-inf":
      return -Infinity;
    default: {
      const score = parseDouble(text);
      if (score === null || Number.isNaN(score)) {
        throw new CommandError("ERR value is not a valid float");
      }
      return score;
    }
  }
}

function register(handlers, { db }) {
  const zset = (key) => db.getTyped(key, "zset");

  handlers.set("ZADD", (client, args) => {
    const key = arg(args, 1);
    const pairs = args.slice(2);
    if (pairs.length === 0 || pairs.length % 2 !== 0) {
      throw new WrongArgs();
    }
    // Parse every score first so a bad one leaves the set untouched.
    const scores = [];
    for (let i = 0; i < pairs.length; i += 2) {
      scores.push(parseScore(pairs[i]));
    }
    let set = zset(key);
    if (set === null) {
      set = new SortedSet();
      db.put(key, set);
    }
    let added = 0;
    scores.forEach((score, i) => {
      if (set.add(pairs[i * 2 + 1], score)) {
        added++;
      }
    });
    db.touch(key);
    return resp.integer(added);
  });

  handlers.set("ZRANK", (client, args) => {
    const set = zset(arg(args, 1));
    const rank = set === null ? null : set.rank(arg(args, 2));
    return rank === null ? resp.NULL_BULK : resp.integer(rank);
  });

  handlers.set("ZRANGE", (client, args) => {
    const set = zset(arg(args, 1));
    if (set === null) {
      return resp.EMPTY_ARRAY;
    }
    const bounds = resolveRange(parseLong(arg(args, 2)), parseLong(arg(args, 3)), set.size);
    return bounds === null ? resp.EMPTY_ARRAY : resp.bulkArray(set.range(bounds[0], bounds[1]));
  });

  handlers.set("ZCARD", (client, args) => {
    const set = zset(arg(args, 1));
    return resp.integer(set === null ? 0 : set.size);
  });

  handlers.set("ZSCORE", (client, args) => {
    const set = zset(arg(args, 1));
    const score = set === null ? null : set.score(arg(args, 2));
    return resp.bulk(score === null ? null : formatNumber(score));
  });

  handlers.set("ZREM", (client, args) => {
    const key = arg(args, 1);
    const set = zset(key);
    if (set === null) {
      return resp.integer(0);
    }
    let removed = 0;
    for (const member of args.slice(2)) {
      if (set.remove(member)) {
        removed++;
      }
    }
    if (set.size === 0) {
      db.remove(key);
    } else if (removed > 0) {
      db.touch(key);
    }
    return resp.integer(removed);
  });
}

module.exports = { register };
