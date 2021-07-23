import type { Args } from "../args.ts";
import type { Database } from "../database.ts";
import { ArityError, CommandError } from "../errors.ts";
import { parseBigLong, parseLong } from "../numbers.ts";
import * as resp from "../resp.ts";
import type { Handlers } from "./types.ts";

/*
 * Bitmaps aren't a type of their own. They're ordinary strings read and written
 * one bit at a time, and bit 0 is the highest bit of the first byte.
 */

// Real Redis stops at 512MB strings, which is 2^32 bits.
const MAX_OFFSET = 2 ** 32 - 1;
const INT_MAX = 2 ** 31 - 1;

export function registerBitmaps(handlers: Handlers, db: Database): void {
  const bytesOf = (key: string): Buffer => db.getString(key) ?? Buffer.alloc(0);

  handlers.set("SETBIT", (_client, args) => {
    const key = args.str(1);
    const offset = parseOffset(args.str(2));
    const bit = args.str(3);
    if (bit !== "0" && bit !== "1") {
      throw new CommandError("ERR bit is not an integer or out of range");
    }
    const current = bytesOf(key);
    const index = Math.floor(offset / 8);
    // Always a fresh copy; new bytes come in as zeros.
    const updated = Buffer.alloc(Math.max(current.length, index + 1));
    current.copy(updated);
    const mask = 0x80 >>> (offset % 8);
    const previous = (updated[index]! & mask) !== 0 ? 1 : 0;
    updated[index] = bit === "1" ? updated[index]! | mask : updated[index]! & ~mask;
    db.put(key, updated);
    return resp.integer(previous);
  });

  handlers.set("GETBIT", (_client, args) => {
    const data = bytesOf(args.str(1));
    const offset = parseOffset(args.str(2));
    const index = Math.floor(offset / 8);
    if (index >= data.length) {
      return resp.integer(0);
    }
    return resp.integer((data[index]! & (0x80 >>> (offset % 8))) !== 0 ? 1 : 0);
  });

  handlers.set("STRLEN", (_client, args) => resp.integer(bytesOf(args.str(1)).length));

  handlers.set("BITCOUNT", (_client, args) => {
    const data = bytesOf(args.str(1));
    let start = 0;
    let end = data.length - 1;
    if (args.length >= 4) {
      // Byte positions, inclusive, and negative ones count back from the end.
      start = clamp(parseLong(args.str(2)), data.length);
      end = Math.min(clamp(parseLong(args.str(3)), data.length), data.length - 1);
    }
    let count = 0;
    for (let i = start; i <= end; i++) {
      count += bitsSet(data[i]!);
    }
    return resp.integer(count);
  });

  handlers.set("BITOP", (_client, args) => bitOp(db, args, bytesOf));
}

function bitOp(db: Database, args: Args, bytesOf: (key: string) => Buffer): Buffer {
  const operation = args.str(1).toUpperCase();
  const destination = args.str(2);
  const sources = args.strsFrom(3);
  if (sources.length === 0) {
    throw new ArityError();
  }
  if (operation === "NOT" && sources.length !== 1) {
    throw new CommandError("ERR BITOP NOT must be called with a single source key.");
  }

  const inputs = sources.map(bytesOf);
  const length = Math.max(0, ...inputs.map((input) => input.length));
  const result = Buffer.alloc(length);
  for (let i = 0; i < length; i++) {
    // Shorter inputs act as if they were padded out with zero bytes.
    let combined = inputs[0]![i] ?? 0;
    for (const input of inputs.slice(1)) {
      const b = input[i] ?? 0;
      switch (operation) {
        case "AND":
          combined &= b;
          break;
        case "OR":
          combined |= b;
          break;
        case "XOR":
          combined ^= b;
          break;
        default:
          throw new CommandError("ERR syntax error");
      }
    }
    result[i] = (operation === "NOT" ? ~combined : combined) & 0xff;
  }

  if (length === 0) {
    db.remove(destination);
  } else {
    db.put(destination, result);
    db.expireAt(destination, null);
  }
  return resp.integer(length);
}

function bitsSet(byte: number): number {
  let count = 0;
  for (let b = byte; b !== 0; b &= b - 1) {
    count++;
  }
  return count;
}

function clamp(index: number, length: number): number {
  if (index < 0) {
    index += length;
  }
  return Math.max(0, Math.min(index, INT_MAX));
}

function parseOffset(text: string): number {
  try {
    const offset = parseBigLong(text);
    if (offset >= 0n && offset <= BigInt(MAX_OFFSET)) {
      return Number(offset);
    }
  } catch {
    // falls through to the error below
  }
  throw new CommandError("ERR bit offset is not an integer or out of range");
}
