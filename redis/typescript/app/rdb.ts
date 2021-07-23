import * as fs from "node:fs";
import type { Database } from "./database.ts";
import { bytes, text } from "./resp.ts";

/*
 * Reads RDB snapshots. Only string values are supported, which covers the
 * challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
 */

const METADATA = 0xfa;
const RESIZE_DB = 0xfb;
const EXPIRE_MILLIS = 0xfc;
const EXPIRE_SECONDS = 0xfd;
const SELECT_DB = 0xfe;
const END = 0xff;
const STRING_VALUE = 0x00;

/** A missing file just means we start out empty. */
export function loadFile(file: string, db: Database): void {
  let data: Buffer;
  try {
    if (!fs.statSync(file).isFile()) {
      return;
    }
    data = fs.readFileSync(file);
  } catch {
    return;
  }
  load(data, db);
}

export function load(data: Buffer, db: Database): void {
  new RdbReader(data).readInto(db);
}

class RdbReader {
  private readonly data: Buffer;
  private position = 0;

  constructor(data: Buffer) {
    this.data = data;
  }

  readInto(db: Database): void {
    if (!text(this.take(9)).startsWith("REDIS")) {
      throw new Error("not an RDB file");
    }

    let expiresAt: number | null = null;
    while (this.position < this.data.length) {
      const opcode = this.byte();
      switch (opcode) {
        case METADATA:
          this.readString(); // name
          this.readString(); // value
          break;
        case SELECT_DB:
          this.readLength();
          break;
        case RESIZE_DB:
          this.readLength(); // how many keys
          this.readLength(); // how many of them expire
          break;
        case EXPIRE_SECONDS:
          expiresAt = this.take(4).readUInt32LE(0) * 1000;
          break;
        case EXPIRE_MILLIS:
          expiresAt = Number(this.take(8).readBigInt64LE(0));
          break;
        case END:
          return; // a checksum follows, which we don't bother checking
        case STRING_VALUE: {
          const key = text(this.readString());
          const value = this.readString();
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

  /**
   * The top two bits of the first byte say how the length is stored: 6 bits,
   * 14 bits, or a full 4 bytes. 0b11 means it's not a length at all but one of
   * the special string encodings, which readString deals with.
   */
  private readLength(): number {
    const first = this.byte();
    switch (first >>> 6) {
      case 0:
        return first & 0x3f;
      case 1:
        return ((first & 0x3f) << 8) | this.byte();
      case 2:
        return this.take(4).readInt32BE(0);
      default:
        throw new Error(`expected a length but found encoding ${first & 0x3f}`);
    }
  }

  private readString(): Buffer {
    const first = this.data[this.position];
    if (first !== undefined && first >>> 6 === 3) {
      this.position++;
      // Small numbers are stored as little-endian integers rather than text.
      switch (first & 0x3f) {
        case 0:
          return bytes(this.take(1).readInt8(0).toString());
        case 1:
          return bytes(this.take(2).readInt16LE(0).toString());
        case 2:
          return bytes(this.take(4).readInt32LE(0).toString());
        default:
          throw new Error("LZF-compressed strings aren't supported");
      }
    }
    return Buffer.from(this.take(this.readLength()));
  }

  private byte(): number {
    return this.take(1)[0]!;
  }

  private take(count: number): Buffer {
    if (count < 0 || this.position + count > this.data.length) {
      throw new Error("RDB file ends too early");
    }
    const slice = this.data.subarray(this.position, this.position + count);
    this.position += count;
    return slice;
  }
}
