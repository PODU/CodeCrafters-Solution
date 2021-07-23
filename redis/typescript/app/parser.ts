import { ProtocolError } from "./errors.ts";
import { text } from "./resp.ts";

export type Parsed<T> = { value: T; size: number };

const STAR = 0x2a;
const DOLLAR = 0x24;
const CR = 0x0d;
const LF = 0x0a;
const COUNT = /^[+-]?[0-9]+$/;

/**
 * Collects bytes from a connection and hands out whole commands. Anything that
 * isn't complete yet stays buffered until more data arrives, so commands can be
 * split across reads, or several can come in one read. Each result says how
 * many bytes it took up, for replication offsets.
 */
export class RespParser {
  private buffer: Buffer = Buffer.alloc(0);

  feed(chunk: Buffer): void {
    this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
  }

  /** The next command's arguments, or undefined until a whole one has arrived. */
  nextCommand(): Parsed<Buffer[]> | undefined {
    const buf = this.buffer;
    if (buf.length === 0) {
      return undefined;
    }
    if (buf[0] !== STAR) {
      // An "inline" command, which is what you get from typing into telnet or nc.
      const line = this.lineAt(0);
      if (line === undefined) {
        return undefined;
      }
      const words = text(line.value).split(/[ \t\n\x0B\f\r]+/).filter((word) => word.length > 0);
      return this.consume(words.map((word) => Buffer.from(word, "latin1")), line.size);
    }

    const header = this.lineAt(1);
    if (header === undefined) {
      return undefined;
    }
    const count = parseCount(header.value);
    let position = 1 + header.size;
    const args: Buffer[] = [];
    for (let i = 0; i < count; i++) {
      if (position >= buf.length) {
        return undefined;
      }
      if (buf[position] !== DOLLAR) {
        throw new ProtocolError(`expected '$' but got ${buf[position]}`);
      }
      const lengthLine = this.lineAt(position + 1);
      if (lengthLine === undefined) {
        return undefined;
      }
      const length = parseCount(lengthLine.value);
      const start = position + 1 + lengthLine.size;
      if (start + length + 2 > buf.length) {
        return undefined;
      }
      args.push(Buffer.from(buf.subarray(start, start + length))); // a copy, not a view
      position = start + length + 2; // the \r\n after the value isn't checked, as in Redis
    }
    return this.consume(args, position);
  }

  /** One line without its line ending, for the replies during a replica handshake. */
  nextLine(): Parsed<string> | undefined {
    const line = this.lineAt(0);
    return line === undefined ? undefined : this.consume(text(line.value), line.size);
  }

  /** The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n. */
  nextSnapshot(): Parsed<Buffer> | undefined {
    const buf = this.buffer;
    if (buf.length === 0) {
      return undefined;
    }
    if (buf[0] !== DOLLAR) {
      throw new ProtocolError(`expected '$' but got ${buf[0]}`);
    }
    const lengthLine = this.lineAt(1);
    if (lengthLine === undefined) {
      return undefined;
    }
    const length = parseCount(lengthLine.value);
    const start = 1 + lengthLine.size;
    if (start + length > buf.length) {
      return undefined;
    }
    return this.consume(Buffer.from(buf.subarray(start, start + length)), start + length);
  }

  /** The line starting at `from`; size includes the \n (and \r) that ended it. */
  private lineAt(from: number): Parsed<Buffer> | undefined {
    const end = this.buffer.indexOf(LF, from);
    if (end < 0) {
      return undefined;
    }
    let content = end;
    if (content > from && this.buffer[content - 1] === CR) {
      content--;
    }
    return { value: this.buffer.subarray(from, content), size: end + 1 - from };
  }

  private consume<T>(value: T, size: number): Parsed<T> {
    this.buffer = this.buffer.subarray(size);
    return { value, size };
  }
}

function parseCount(line: Buffer): number {
  const value = text(line);
  if (!COUNT.test(value)) {
    throw new ProtocolError(`bad length '${value}'`);
  }
  const count = Number(value);
  if (count < 0 || count > 0x7fffffff) {
    throw new ProtocolError(`bad length '${value}'`);
  }
  return count;
}
