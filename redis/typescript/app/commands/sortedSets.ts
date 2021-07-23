import type { Args } from "../args.ts";
import type { Database } from "../database.ts";
import { ArityError, CommandError, NumberFormatError } from "../errors.ts";
import { formatNumber, parseDouble, parseLong } from "../numbers.ts";
import * as resp from "../resp.ts";
import { SortedSet } from "../sortedSet.ts";
import { resolveRange } from "./lists.ts";
import type { Handlers } from "./types.ts";

export function registerSortedSets(handlers: Handlers, db: Database): void {
  handlers.set("ZADD", (_client, args) => add(db, args));
  handlers.set("ZRANK", (_client, args) => {
    const set = db.getSortedSet(args.str(1));
    const rank = set === undefined ? undefined : set.rank(args.str(2));
    return rank === undefined ? resp.NULL_BULK : resp.integer(rank);
  });
  handlers.set("ZRANGE", (_client, args) => {
    const set = db.getSortedSet(args.str(1));
    if (set === undefined) {
      return resp.EMPTY_ARRAY;
    }
    const bounds = resolveRange(parseLong(args.str(2)), parseLong(args.str(3)), set.size);
    return bounds === null ? resp.EMPTY_ARRAY : resp.bulkArray(set.range(bounds[0], bounds[1]));
  });
  handlers.set("ZCARD", (_client, args) => resp.integer(db.getSortedSet(args.str(1))?.size ?? 0));
  handlers.set("ZSCORE", (_client, args) => {
    const set = db.getSortedSet(args.str(1));
    const score = set === undefined ? undefined : set.score(args.str(2));
    return resp.bulk(score === undefined ? null : formatNumber(score));
  });
  handlers.set("ZREM", (_client, args) => remove(db, args));
}

function add(db: Database, args: Args): Buffer {
  const key = args.str(1);
  const pairs = args.strsFrom(2);
  if (pairs.length === 0 || pairs.length % 2 !== 0) {
    throw new ArityError();
  }
  // Parse every score first so a bad one leaves the set untouched.
  const scores: number[] = [];
  for (let i = 0; i < pairs.length; i += 2) {
    scores.push(parseScore(pairs[i]!));
  }

  let set = db.getSortedSet(key);
  if (set === undefined) {
    set = new SortedSet();
    db.put(key, set);
  }
  let added = 0;
  scores.forEach((score, i) => {
    if (set.add(pairs[i * 2 + 1]!, score)) {
      added++;
    }
  });
  db.touch(key);
  return resp.integer(added);
}

function remove(db: Database, args: Args): Buffer {
  const key = args.str(1);
  const set = db.getSortedSet(key);
  if (set === undefined) {
    return resp.integer(0);
  }
  const removed = args.strsFrom(2).filter((member) => set.remove(member)).length;
  if (set.size === 0) {
    db.remove(key);
  } else if (removed > 0) {
    db.touch(key);
  }
  return resp.integer(removed);
}

function parseScore(text: string): number {
  switch (text.toLowerCase()) {
    case "inf":
    case "+inf":
      return Infinity;
    case "-inf":
      return -Infinity;
  }
  try {
    const score = parseDouble(text);
    if (!Number.isNaN(score)) {
      return score;
    }
  } catch (error) {
    if (!(error instanceof NumberFormatError)) {
      throw error;
    }
  }
  throw new CommandError("ERR value is not a valid float");
}
