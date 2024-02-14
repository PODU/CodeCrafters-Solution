"use strict";
// Parses commands out of the bytes a connection has received so far.

class ProtocolError extends Error {}

const CR = 13;
const LF = 10;

function parseLength(text) {
  if (!/^[+-]?[0-9]+$/.test(text)) {
    throw new ProtocolError(`invalid length '${text}'`);
  }
  const n = Number(text);
  if (n < 0 || n > 0x7fffffff) {
    throw new ProtocolError(`invalid length ${n}`);
  }
  return n;
}

/** The line starting at buf[pos] (without its line ending) and where the next one starts, or null if incomplete. */
function readLine(buf, pos) {
  const nl = buf.indexOf(LF, pos);
  if (nl < 0) {
    return null;
  }
  const end = nl > pos && buf[nl - 1] === CR ? nl - 1 : nl;
  return { line: buf.toString("latin1", pos, end), next: nl + 1 };
}

/**
 * The next command starting at buf[pos], as { args, end } where end is where
 * the following one starts. Null when it hasn't fully arrived yet. args can be
 * empty (a blank line or "*0"), which callers just skip.
 */
function parseCommand(buf, pos = 0) {
  if (pos >= buf.length) {
    return null;
  }
  if (buf[pos] !== 0x2a /* '*' */) {
    // An "inline" command, which is what you get from typing into telnet or nc.
    const read = readLine(buf, pos);
    if (read === null) {
      return null;
    }
    const words = read.line
      .replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, "")
      .split(/[ \t\n\x0B\f\r]+/)
      .filter((word) => word.length > 0);
    return { args: words, end: read.next };
  }

  const header = readLine(buf, pos + 1);
  if (header === null) {
    return null;
  }
  const count = parseLength(header.line);
  const args = [];
  let at = header.next;
  for (let i = 0; i < count; i++) {
    if (at >= buf.length) {
      return null;
    }
    if (buf[at] !== 0x24 /* '$' */) {
      throw new ProtocolError(`expected '$' but got ${buf[at]}`);
    }
    const lengthLine = readLine(buf, at + 1);
    if (lengthLine === null) {
      return null;
    }
    const start = lengthLine.next;
    const length = parseLength(lengthLine.line);
    if (start + length + 2 > buf.length) {
      return null;
    }
    args.push(buf.toString("latin1", start, start + length));
    at = start + length + 2; // skip the \r\n after the value
  }
  return { args, end: at };
}

module.exports = { parseCommand, readLine, ProtocolError };
