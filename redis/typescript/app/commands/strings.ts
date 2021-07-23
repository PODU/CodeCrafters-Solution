import type { Args } from "../args.ts";
import type { Database } from "../database.ts";
import { CommandError } from "../errors.ts";
import { fitsInLong, parseBigLong, parseLong } from "../numbers.ts";
import * as resp from "../resp.ts";
import type { Handlers } from "./types.ts";

/** Plain string keys, plus the commands that work on any key. */
export function registerStrings(handlers: Handlers, db: Database): void {
  handlers.set("SET", (_client, args) => set(db, args));
  handlers.set("GET", (_client, args) => resp.bulk(db.getString(args.str(1))));
  handlers.set("DEL", (_client, args) => {
    if (args.length < 2) {
      throw new CommandError(`ERR wrong number of arguments for 'del' command`);
    }
    return resp.integer(args.strsFrom(1).filter((key) => db.remove(key)).length);
  });
  handlers.set("INCR", (_client, args) => incr(db, args.str(1)));
  handlers.set("TYPE", (_client, args) => resp.simple(db.typeOf(args.str(1))));
  handlers.set("KEYS", (_client, args) => {
    const pattern = globToRegex(args.str(1));
    return resp.bulkArray(db.keys().filter((key) => pattern.test(key)));
  });
}

function set(db: Database, args: Args): Buffer {
  const key = args.str(1);
  let deadline: number | null = null;
  for (let i = 3; i < args.length; i++) {
    switch (args.str(i).toUpperCase()) {
      case "EX":
        deadline = Date.now() + parseLong(args.str(++i)) * 1000;
        break;
      case "PX":
        deadline = Date.now() + parseLong(args.str(++i));
        break;
      default:
        throw new CommandError("ERR syntax error");
    }
  }
  db.put(key, args.buf(2));
  db.expireAt(key, deadline);
  return resp.OK;
}

function incr(db: Database, key: string): Buffer {
  const current = db.getString(key);
  let value: bigint;
  try {
    value = (current === undefined ? 0n : parseBigLong(resp.text(current))) + 1n;
  } catch {
    throw new CommandError("ERR value is not an integer or out of range");
  }
  if (!fitsInLong(value)) {
    throw new CommandError("ERR value is not an integer or out of range");
  }
  db.put(key, resp.bytes(value.toString()));
  return resp.integer(value);
}

const REGEX_SPECIAL = /[.*+?^${}()|[\]\\/-]/g;

function quote(char: string): string {
  return char.replace(REGEX_SPECIAL, "\\$&");
}

/** Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape. */
export function globToRegex(glob: string): RegExp {
  let regex = "";
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i]!;
    switch (c) {
      case "*":
        regex += ".*";
        break;
      case "?":
        regex += ".";
        break;
      case "[": {
        const close = glob.indexOf("]", i + 1);
        if (close < 0) {
          regex += "\\[";
        } else {
          const set = glob.slice(i + 1, close).replaceAll("\\", "\\\\");
          regex += `[${set.startsWith("^") ? `\\${set}` : set}]`;
          i = close;
        }
        break;
      }
      case "\\":
        if (i + 1 < glob.length) {
          regex += quote(glob[++i]!);
        }
        break;
      default:
        regex += quote(c);
    }
  }
  return new RegExp(`^(?:${regex})$`, "s");
}
