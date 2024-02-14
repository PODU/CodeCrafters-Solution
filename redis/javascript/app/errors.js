"use strict";
// Errors a command can throw, which Commands.execute turns into error replies,
// plus the argument and number parsing helpers that throw them.

/** The message goes back to the client as it is. */
class CommandError extends Error {
  static wrongType() {
    return new CommandError("WRONGTYPE Operation against a key holding the wrong kind of value");
  }
}

/** Becomes "ERR wrong number of arguments for '<name>' command". */
class WrongArgs extends Error {}

/** Becomes "ERR value is not an integer or out of range". */
class NotInteger extends Error {}

/** args[i], or WrongArgs if the client didn't send that many. */
function arg(args, i) {
  if (i >= args.length) {
    throw new WrongArgs();
  }
  return args[i];
}

/** args from index `from` on; WrongArgs if even `from` is past the end. */
function rest(args, from) {
  if (from > args.length) {
    throw new WrongArgs();
  }
  return args.slice(from);
}

const LONG_MIN = -(2n ** 63n);
const LONG_MAX = 2n ** 63n - 1n;

/** A signed 64-bit integer as a BigInt, with the same rules as Java's Long.parseLong. */
function parseBigLong(text) {
  if (!/^[+-]?[0-9]+$/.test(text)) {
    throw new NotInteger();
  }
  const value = BigInt(text);
  if (value < LONG_MIN || value > LONG_MAX) {
    throw new NotInteger();
  }
  return value;
}

function parseLong(text) {
  return Number(parseBigLong(text));
}

/** A signed 32-bit integer, like Java's Integer.parseInt. */
function parseInt32(text) {
  const value = parseBigLong(text);
  if (value < -(2n ** 31n) || value >= 2n ** 31n) {
    throw new NotInteger();
  }
  return Number(value);
}

/** Like Java's Double.parseDouble (surrounding whitespace allowed, NaN and Infinity spelled out). Null when invalid. */
function parseDouble(text) {
  const trimmed = text.replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, "");
  const m = /^([+-]?)(NaN|Infinity|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)[fFdD]?$/.exec(trimmed);
  return m ? Number(m[1] + m[2]) : null;
}

module.exports = { CommandError, WrongArgs, NotInteger, arg, rest, parseBigLong, parseLong, parseInt32, parseDouble };
