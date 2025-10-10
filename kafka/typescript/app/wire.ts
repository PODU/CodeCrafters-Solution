// Kafka's primitive types. Everything is big-endian. "Compact" types belong to
// the newer flexible versions: their lengths are unsigned varints holding
// length + 1, so 0 can mean null.

export class WireReader {
  readonly buffer: Buffer;
  position: number;
  readonly end: number;

  constructor(buffer: Buffer, offset = 0, length = buffer.length - offset) {
    this.buffer = buffer;
    this.position = offset;
    this.end = offset + length;
  }

  #need(count: number): void {
    if (count < 0 || this.position + count > this.end) {
      throw new RangeError(`read past end of buffer (${count} bytes at ${this.position})`);
    }
  }

  int8(): number {
    this.#need(1);
    return this.buffer.readInt8(this.position++);
  }

  int16(): number {
    this.#need(2);
    const value = this.buffer.readInt16BE(this.position);
    this.position += 2;
    return value;
  }

  int32(): number {
    this.#need(4);
    const value = this.buffer.readInt32BE(this.position);
    this.position += 4;
    return value;
  }

  int64(): bigint {
    this.#need(8);
    const value = this.buffer.readBigInt64BE(this.position);
    this.position += 8;
    return value;
  }

  bytes(count: number): Buffer {
    this.#need(count);
    const bytes = this.buffer.subarray(this.position, this.position + count);
    this.position += count;
    return bytes;
  }

  uuid(): Buffer {
    return this.bytes(16);
  }

  /** Seven bits per byte, low bits first. The top bit says another byte follows. */
  unsignedVarint(): number {
    let value = 0;
    let multiplier = 1;
    while (true) {
      this.#need(1);
      const b = this.buffer[this.position++]!;
      value += (b & 0x7f) * multiplier;
      if ((b & 0x80) === 0) return value;
      multiplier *= 128;
    }
  }

  /** Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2... */
  varint(): number {
    const raw = this.unsignedVarint();
    return raw % 2 === 0 ? raw / 2 : -(raw + 1) / 2;
  }

  /** The old-style string: an int16 length, -1 for null. */
  nullableString(): string | null {
    const length = this.int16();
    return length < 0 ? null : this.bytes(length).toString("utf8");
  }

  compactString(): string | null {
    const length = this.unsignedVarint() - 1;
    return length < 0 ? null : this.bytes(length).toString("utf8");
  }

  /** -1 for a null array. */
  compactArrayLength(): number {
    return this.unsignedVarint() - 1;
  }

  /** COMPACT_RECORDS: raw record batch bytes, possibly null. */
  compactBytes(): Buffer | null {
    const length = this.unsignedVarint() - 1;
    return length < 0 ? null : this.bytes(length);
  }

  /** Tagged fields are optional extras. We don't use any, so we just step over them. */
  skipTaggedFields(): void {
    const count = this.unsignedVarint();
    for (let i = 0; i < count; i++) {
      this.unsignedVarint(); // tag
      this.bytes(this.unsignedVarint());
    }
  }
}

export class WireWriter {
  #chunks: Buffer[] = [];

  #fixed(size: number, write: (buffer: Buffer) => void): this {
    const buffer = Buffer.alloc(size);
    write(buffer);
    this.#chunks.push(buffer);
    return this;
  }

  int8(value: number): this {
    return this.#fixed(1, (b) => b.writeInt8(value));
  }

  bool(value: boolean): this {
    return this.int8(value ? 1 : 0);
  }

  int16(value: number): this {
    return this.#fixed(2, (b) => b.writeInt16BE(value));
  }

  int32(value: number): this {
    return this.#fixed(4, (b) => b.writeInt32BE(value));
  }

  int64(value: bigint | number): this {
    return this.#fixed(8, (b) => b.writeBigInt64BE(BigInt(value)));
  }

  bytes(bytes: Uint8Array): this {
    this.#chunks.push(Buffer.from(bytes));
    return this;
  }

  uuid(uuid: Uint8Array): this {
    return this.bytes(uuid);
  }

  unsignedVarint(value: number): this {
    const out: number[] = [];
    while (value > 0x7f) {
      out.push((value & 0x7f) | 0x80);
      value = Math.floor(value / 128);
    }
    out.push(value);
    this.#chunks.push(Buffer.from(out));
    return this;
  }

  compactString(text: string | null): this {
    if (text === null) return this.unsignedVarint(0);
    const bytes = Buffer.from(text, "utf8");
    return this.unsignedVarint(bytes.length + 1).bytes(bytes);
  }

  /** COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1. */
  compactBytes(bytes: Uint8Array | null): this {
    if (bytes === null) return this.unsignedVarint(0);
    return this.unsignedVarint(bytes.length + 1).bytes(bytes);
  }

  compactArray<T>(items: readonly T[], writeItem: (item: T) => void): this {
    this.unsignedVarint(items.length + 1);
    for (const item of items) writeItem(item);
    return this;
  }

  compactInt32Array(items: readonly number[]): this {
    return this.compactArray(items, (item) => this.int32(item));
  }

  /** An empty set of tagged fields, which ends every flexible-version structure. */
  emptyTaggedFields(): this {
    return this.unsignedVarint(0);
  }

  toBuffer(): Buffer {
    return Buffer.concat(this.#chunks);
  }
}
