/**
 * Bencode, the format torrent files and trackers use. Decoded values are:
 *   strings      -> Buffer (they're often binary, like piece hashes)
 *   integers     -> number
 *   lists        -> BValue[]
 *   dictionaries -> Map<string, BValue>, keys in Latin-1 so every byte survives
 *
 * Dictionaries come back with their keys sorted, and encoding sorts them too, so
 * re-encoding gives back the exact bytes. The info hash depends on that.
 */
export type BValue = Buffer | number | BValue[] | BDictionary;
export type BDictionary = Map<string, BValue>;

/** What encode() accepts: decoded values, plus plain strings (written as Latin-1). */
export type Encodable = Buffer | Uint8Array | string | number | Encodable[] | Map<string, Encodable>;

const E = 0x65; // 'e'

class Decoder {
  private readonly data: Uint8Array;
  position: number;

  constructor(data: Uint8Array, position: number) {
    this.data = data;
    this.position = position;
  }

  next(): BValue {
    const type = this.byteAt(this.position);
    if (type === 0x69 /* i */) {
      this.position++;
      return parseInteger(this.readUntil(E));
    }
    if (type === 0x6c /* l */) {
      this.position++;
      const list: BValue[] = [];
      while (this.byteAt(this.position) !== E) {
        list.push(this.next());
      }
      this.position++;
      return list;
    }
    if (type === 0x64 /* d */) {
      this.position++;
      const entries = new Map<string, BValue>();
      while (this.byteAt(this.position) !== E) {
        const key = this.next();
        if (!Buffer.isBuffer(key)) {
          throw new Error(`dictionary key at byte ${this.position} isn't a string`);
        }
        entries.set(key.toString("latin1"), this.next());
      }
      this.position++;
      return sortedDictionary(entries);
    }
    if (type >= 0x30 && type <= 0x39) {
      const lengthText = this.readUntil(0x3a /* : */);
      if (!/^\d+$/.test(lengthText)) {
        throw new Error(`bad string length "${lengthText}"`);
      }
      const length = Number(lengthText);
      if (this.position + length > this.data.length) {
        throw new Error("string runs past the end of the data");
      }
      // Copy, so the value doesn't keep the whole input alive or change with it.
      const bytes = Buffer.from(this.data.subarray(this.position, this.position + length));
      this.position += length;
      return bytes;
    }
    throw new Error(`unexpected byte '${String.fromCharCode(type)}' at position ${this.position}`);
  }

  private byteAt(index: number): number {
    const value = this.data[index];
    if (value === undefined) {
      throw new Error("unexpected end of bencoded data");
    }
    return value;
  }

  private readUntil(terminator: number): string {
    const start = this.position;
    while (this.byteAt(this.position) !== terminator) {
      this.position++;
    }
    return Buffer.from(this.data.subarray(start, this.position++)).toString("ascii");
  }
}

function parseInteger(text: string): number {
  if (!/^[+-]?\d+$/.test(text)) {
    throw new Error(`bad integer "${text}"`);
  }
  const value = Number(text);
  if (!Number.isSafeInteger(value)) {
    throw new Error(`integer ${text} is too big`);
  }
  return value;
}

function sortedDictionary(entries: BDictionary): BDictionary {
  // Latin-1 keys are all below U+0100, so sorting by UTF-16 code unit is sorting by byte.
  return new Map([...entries].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));
}

export function decode(data: Uint8Array): BValue {
  const decoder = new Decoder(data, 0);
  const value = decoder.next();
  if (decoder.position !== data.length) {
    throw new Error(`trailing data after bencoded value at byte ${decoder.position}`);
  }
  return value;
}

// Some messages carry raw bytes after the bencoded part, so report where it ended.
export function decodePrefix(data: Uint8Array): { value: BValue; end: number } {
  const decoder = new Decoder(data, 0);
  const value = decoder.next();
  return { value, end: decoder.position };
}

export function encode(value: Encodable): Buffer {
  const parts: Buffer[] = [];
  write(value, parts);
  return Buffer.concat(parts);
}

function write(value: Encodable, out: Buffer[]): void {
  if (typeof value === "string") {
    write(Buffer.from(value, "latin1"), out);
  } else if (typeof value === "number") {
    if (!Number.isInteger(value)) {
      throw new Error(`can't bencode the non-integer ${value}`);
    }
    out.push(Buffer.from(`i${value}e`, "ascii"));
  } else if (value instanceof Uint8Array) {
    out.push(Buffer.from(`${value.length}:`, "ascii"), Buffer.from(value));
  } else if (Array.isArray(value)) {
    out.push(Buffer.from("l"));
    for (const item of value) {
      write(item, out);
    }
    out.push(Buffer.from("e"));
  } else {
    out.push(Buffer.from("d"));
    // Keys must be in byte order; for Latin-1 strings that's code unit order.
    for (const key of [...value.keys()].sort()) {
      write(key, out);
      write(value.get(key) as Encodable, out);
    }
    out.push(Buffer.from("e"));
  }
}

export function asDictionary(value: BValue | undefined, what = "value"): BDictionary {
  if (!(value instanceof Map)) {
    throw new Error(`expected ${what} to be a dictionary`);
  }
  return value;
}

export function asBytes(value: BValue | undefined, what = "value"): Buffer {
  if (!Buffer.isBuffer(value)) {
    throw new Error(`expected ${what} to be a string`);
  }
  return value;
}

export function asInteger(value: BValue | undefined, what = "value"): number {
  if (typeof value !== "number") {
    throw new Error(`expected ${what} to be an integer`);
  }
  return value;
}
