/**
 * Bencode, the format torrent files and trackers use. Decoded values are:
 *   strings      -> Buffer (they're often binary, like piece hashes)
 *   integers     -> number, or bigint if too big to hold exactly in a number
 *   lists        -> Array
 *   dictionaries -> Map<string, value>, keys in Latin-1 so every byte survives
 *
 * The encoder writes dictionary keys in byte order, so re-encoding gives back
 * the exact bytes. The info hash depends on that.
 */

const LONG_MIN = -(2n ** 63n);
const LONG_MAX = 2n ** 63n - 1n;

export class BencodeError extends Error {}

class Decoder {
  constructor(data, position = 0) {
    this.data = data;
    this.position = position;
  }

  next() {
    const { data } = this;
    if (this.position >= data.length) {
      throw new BencodeError("unexpected end of bencoded data");
    }
    const type = data[this.position];
    if (type === 0x69 /* i */) {
      this.position++;
      return parseInteger(this.readUntil("e"));
    }
    if (type === 0x6c /* l */) {
      this.position++;
      const list = [];
      while (this.peek() !== 0x65 /* e */) {
        list.push(this.next());
      }
      this.position++;
      return list;
    }
    if (type === 0x64 /* d */) {
      this.position++;
      const dictionary = new Map();
      while (this.peek() !== 0x65 /* e */) {
        const key = this.next();
        if (!Buffer.isBuffer(key)) {
          throw new BencodeError(`dictionary key at byte ${this.position} isn't a string`);
        }
        dictionary.set(key.toString("latin1"), this.next());
      }
      this.position++;
      return dictionary;
    }
    if (type >= 0x30 && type <= 0x39) {
      const text = this.readUntil(":");
      if (!/^\d+$/.test(text)) {
        throw new BencodeError(`bad string length "${text}"`);
      }
      const length = Number(text);
      if (this.position + length > data.length) {
        throw new BencodeError("string runs past the end of the data");
      }
      const string = Buffer.from(data.subarray(this.position, this.position + length));
      this.position += length;
      return string;
    }
    throw new BencodeError(
      `unexpected byte '${String.fromCharCode(type)}' at position ${this.position}`,
    );
  }

  peek() {
    if (this.position >= this.data.length) {
      throw new BencodeError("unexpected end of bencoded data");
    }
    return this.data[this.position];
  }

  readUntil(terminator) {
    const end = this.data.indexOf(terminator, this.position, "latin1");
    if (end < 0) {
      throw new BencodeError(`missing '${terminator}' after byte ${this.position}`);
    }
    const text = this.data.toString("ascii", this.position, end);
    this.position = end + 1;
    return text;
  }
}

/** Integers are 64-bit signed, as in the Java version. Small ones become numbers. */
function parseInteger(text) {
  if (!/^[+-]?\d+$/.test(text)) {
    throw new BencodeError(`bad integer "${text}"`);
  }
  const value = BigInt(text.startsWith("+") ? text.slice(1) : text);
  if (value < LONG_MIN || value > LONG_MAX) {
    throw new BencodeError(`integer out of range: ${text}`);
  }
  return value >= BigInt(Number.MIN_SAFE_INTEGER) && value <= BigInt(Number.MAX_SAFE_INTEGER)
    ? Number(value)
    : value;
}

export function decode(data) {
  const decoder = new Decoder(data);
  const value = decoder.next();
  if (decoder.position !== data.length) {
    throw new BencodeError(`trailing data after bencoded value at byte ${decoder.position}`);
  }
  return value;
}

/** Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it. */
export function decodePrefix(data) {
  const decoder = new Decoder(data);
  const value = decoder.next();
  return { value, end: decoder.position };
}

export function encode(value) {
  const parts = [];
  write(value, parts);
  return Buffer.concat(parts);
}

function write(value, parts) {
  if (Buffer.isBuffer(value)) {
    parts.push(Buffer.from(`${value.length}:`, "ascii"), value);
  } else if (typeof value === "string") {
    write(Buffer.from(value, "latin1"), parts);
  } else if (typeof value === "bigint" || (typeof value === "number" && Number.isInteger(value))) {
    parts.push(Buffer.from(`i${value}e`, "ascii"));
  } else if (Array.isArray(value)) {
    parts.push(Buffer.from("l"));
    value.forEach((item) => write(item, parts));
    parts.push(Buffer.from("e"));
  } else if (value instanceof Map) {
    parts.push(Buffer.from("d"));
    // Bencode wants keys in byte order. Latin-1 strings compare the same way as their bytes.
    for (const key of [...value.keys()].sort()) {
      write(key, parts);
      write(value.get(key), parts);
    }
    parts.push(Buffer.from("e"));
  } else {
    throw new BencodeError(`can't bencode a ${value === null ? "null" : typeof value}`);
  }
}
