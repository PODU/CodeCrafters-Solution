"use strict";
// Bitmaps aren't a type of their own. They're ordinary strings read and written
// one bit at a time, and bit 0 is the highest bit of the first byte.

const resp = require("../resp");
const { CommandError, WrongArgs, arg, parseLong, parseBigLong } = require("../errors");

// Real Redis stops at 512MB strings, which is 2^32 bits.
const MAX_OFFSET = 2n ** 32n - 1n;

function parseOffset(text) {
  try {
    const offset = parseBigLong(text);
    if (offset >= 0n && offset <= MAX_OFFSET) {
      return Number(offset);
    }
  } catch (e) {
    // falls through to the error below
  }
  throw new CommandError("ERR bit offset is not an integer or out of range");
}

/** Byte positions are inclusive, and negative ones count back from the end. */
function clamp(index, length) {
  if (index < 0) {
    index += length;
  }
  return Math.max(0, Math.min(index, 0x7fffffff));
}

function popCount(byte) {
  let count = 0;
  for (let b = byte; b; b &= b - 1) {
    count++;
  }
  return count;
}

function register(handlers, { db }) {
  const bytesOf = (key) => {
    const value = db.getTyped(key, "string");
    return value === null ? Buffer.alloc(0) : Buffer.from(value, "latin1");
  };

  handlers.set("SETBIT", (client, args) => {
    const key = arg(args, 1);
    const offset = parseOffset(arg(args, 2));
    const bit = arg(args, 3);
    if (bit !== "0" && bit !== "1") {
      throw new CommandError("ERR bit is not an integer or out of range");
    }

    let bytes = bytesOf(key);
    const index = Math.floor(offset / 8);
    if (index >= bytes.length) {
      const grown = Buffer.alloc(index + 1); // new bytes come in as zeros
      bytes.copy(grown);
      bytes = grown;
    }
    const mask = 0x80 >>> offset % 8;
    const previous = bytes[index] & mask ? 1 : 0;
    if (bit === "1") {
      bytes[index] |= mask;
    } else {
      bytes[index] &= ~mask;
    }
    db.put(key, bytes.toString("latin1"));
    return resp.integer(previous);
  });

  handlers.set("GETBIT", (client, args) => {
    const bytes = bytesOf(arg(args, 1));
    const offset = parseOffset(arg(args, 2));
    const index = Math.floor(offset / 8);
    if (index >= bytes.length) {
      return resp.integer(0);
    }
    return resp.integer(bytes[index] & (0x80 >>> offset % 8) ? 1 : 0);
  });

  handlers.set("STRLEN", (client, args) => resp.integer(bytesOf(arg(args, 1)).length));

  handlers.set("BITCOUNT", (client, args) => {
    const bytes = bytesOf(arg(args, 1));
    let start = 0;
    let end = bytes.length - 1;
    if (args.length >= 4) {
      start = clamp(parseLong(args[2]), bytes.length);
      end = Math.min(clamp(parseLong(args[3]), bytes.length), bytes.length - 1);
    }
    let count = 0;
    for (let i = start; i <= end; i++) {
      count += popCount(bytes[i]);
    }
    return resp.integer(count);
  });

  handlers.set("BITOP", (client, args) => {
    const operation = arg(args, 1).toUpperCase();
    const destination = arg(args, 2);
    const sources = args.slice(3);
    if (sources.length === 0) {
      throw new WrongArgs();
    }
    if (operation === "NOT" && sources.length !== 1) {
      throw new CommandError("ERR BITOP NOT must be called with a single source key.");
    }

    const inputs = sources.map(bytesOf);
    const length = Math.max(0, ...inputs.map((input) => input.length));
    const result = Buffer.alloc(length);
    for (let i = 0; i < length; i++) {
      // Shorter inputs act as if they were padded out with zero bytes.
      let combined = i < inputs[0].length ? inputs[0][i] : 0;
      for (const input of inputs.slice(1)) {
        const b = i < input.length ? input[i] : 0;
        if (operation === "AND") {
          combined &= b;
        } else if (operation === "OR") {
          combined |= b;
        } else if (operation === "XOR") {
          combined ^= b;
        } else {
          throw new CommandError("ERR syntax error");
        }
      }
      result[i] = (operation === "NOT" ? ~combined : combined) & 0xff;
    }

    if (length === 0) {
      db.remove(destination);
    } else {
      db.put(destination, result.toString("latin1"));
      db.expireAt(destination, null);
    }
    return resp.integer(length);
  });
}

module.exports = { register };
