"use strict";
// Reads RDB snapshots. Only string values are supported, which covers the
// challenge. The file layout is described at https://rdb.fnordig.de/file_format.html

const fs = require("fs");

const METADATA = 0xfa;
const RESIZE_DB = 0xfb;
const EXPIRE_MILLIS = 0xfc;
const EXPIRE_SECONDS = 0xfd;
const SELECT_DB = 0xfe;
const END = 0xff;
const STRING_VALUE = 0x00;

class RdbReader {
  constructor(data) {
    this.data = data;
    this.pos = 0;
  }

  need(n) {
    if (this.pos + n > this.data.length) {
      throw new Error("RDB data ends too early");
    }
    const at = this.pos;
    this.pos += n;
    return at;
  }

  byte() {
    return this.data[this.need(1)];
  }

  /**
   * The top two bits of the first byte say how the length is stored: 6 bits,
   * 14 bits, or a full 4 bytes. 0b11 means it's not a length at all but one of
   * the special string encodings, which string() deals with.
   */
  length() {
    const first = this.byte();
    switch (first >>> 6) {
      case 0:
        return first & 0x3f;
      case 1:
        return ((first & 0x3f) << 8) | this.byte();
      case 2:
        return this.data.readInt32BE(this.need(4));
      default:
        throw new Error(`expected a length but found encoding ${first & 0x3f}`);
    }
  }

  string() {
    this.need(0);
    const first = this.data[this.pos];
    if (first >>> 6 === 3) {
      this.pos++;
      // Small numbers are stored as little-endian integers rather than text.
      switch (first & 0x3f) {
        case 0:
          return String(this.data.readInt8(this.need(1)));
        case 1:
          return String(this.data.readInt16LE(this.need(2)));
        case 2:
          return String(this.data.readInt32LE(this.need(4)));
        default:
          throw new Error("LZF-compressed strings aren't supported");
      }
    }
    const n = this.length();
    const at = this.need(n);
    return this.data.toString("latin1", at, at + n);
  }
}

function loadBytes(data, db) {
  const reader = new RdbReader(data);
  const header = data.toString("latin1", reader.need(9), 9);
  if (!header.startsWith("REDIS")) {
    throw new Error("not an RDB file");
  }

  let expiresAt = null;
  while (reader.pos < data.length) {
    const opcode = reader.byte();
    switch (opcode) {
      case METADATA:
        reader.string(); // name
        reader.string(); // value
        break;
      case SELECT_DB:
        reader.length();
        break;
      case RESIZE_DB:
        reader.length(); // how many keys
        reader.length(); // how many of them expire
        break;
      case EXPIRE_SECONDS:
        expiresAt = data.readUInt32LE(reader.need(4)) * 1000;
        break;
      case EXPIRE_MILLIS:
        expiresAt = Number(data.readBigInt64LE(reader.need(8)));
        break;
      case END:
        return; // a checksum follows, which we don't bother checking
      case STRING_VALUE: {
        const key = reader.string();
        const value = reader.string();
        if (expiresAt === null || expiresAt > Date.now()) {
          db.put(key, value);
          db.expireAt(key, expiresAt);
        }
        expiresAt = null;
        break;
      }
      default:
        throw new Error(`unsupported RDB value type ${opcode}`);
    }
  }
}

/** A missing file just means we start out empty. */
function loadFile(file, db) {
  let stat;
  try {
    stat = fs.statSync(file);
  } catch (e) {
    return;
  }
  if (stat.isFile()) {
    loadBytes(fs.readFileSync(file), db);
  }
}

module.exports = { loadBytes, loadFile };
