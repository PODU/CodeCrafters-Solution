// Kafka's primitive types. Everything is big-endian. "Compact" types belong to
// the newer flexible versions: their lengths are unsigned varints holding
// length + 1, so 0 can mean null.

export class WireReader {
  constructor(buffer, offset = 0, length = buffer.length - offset) {
    this.buffer = buffer;
    this.position = offset;
    this.end = offset + length;
  }

  #need(count) {
    if (count < 0 || this.position + count > this.end) {
      throw new RangeError(`read past end of buffer (${count} bytes at ${this.position})`);
    }
  }

  int8() {
    this.#need(1);
    return this.buffer.readInt8(this.position++);
  }

  int16() {
    this.#need(2);
    const value = this.buffer.readInt16BE(this.position);
    this.position += 2;
    return value;
  }

  int32() {
    this.#need(4);
    const value = this.buffer.readInt32BE(this.position);
    this.position += 4;
    return value;
  }

  int64() {
    this.#need(8);
    const value = this.buffer.readBigInt64BE(this.position);
    this.position += 8;
    return value;
  }

  bytes(count) {
    this.#need(count);
    const bytes = this.buffer.subarray(this.position, this.position + count);
    this.position += count;
    return bytes;
  }

  uuid() {
    return this.bytes(16);
  }

  /** Seven bits per byte, low bits first. The top bit says another byte follows. */
  unsignedVarint() {
    let value = 0;
    let multiplier = 1;
    while (true) {
      this.#need(1);
      const b = this.buffer[this.position++];
      value += (b & 0x7f) * multiplier;
      if ((b & 0x80) === 0) return value;
      multiplier *= 128;
    }
  }

  /** Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2... */
  varint() {
    const raw = this.unsignedVarint();
    return raw % 2 === 0 ? raw / 2 : -(raw + 1) / 2;
  }

  /** The old-style string: an int16 length, -1 for null. */
  nullableString() {
    const length = this.int16();
    return length < 0 ? null : this.bytes(length).toString("utf8");
  }

  compactString() {
    const length = this.unsignedVarint() - 1;
    return length < 0 ? null : this.bytes(length).toString("utf8");
  }

  /** Number of elements in a compact array, or -1 for a null one. */
  compactArrayLength() {
    return this.unsignedVarint() - 1;
  }

  /** COMPACT_RECORDS: raw record batch bytes, possibly null. */
  compactBytes() {
    const length = this.unsignedVarint() - 1;
    return length < 0 ? null : this.bytes(length);
  }

  /** Tagged fields are optional extras. We don't use any, so we just step over them. */
  skipTaggedFields() {
    const count = this.unsignedVarint();
    for (let i = 0; i < count; i++) {
      this.unsignedVarint(); // tag
      this.bytes(this.unsignedVarint());
    }
  }
}

/** Writes Kafka's primitive types. The mirror image of WireReader. */
export class WireWriter {
  #chunks = [];

  #fixed(size, write) {
    const buffer = Buffer.alloc(size);
    write(buffer);
    this.#chunks.push(buffer);
    return this;
  }

  int8(value) {
    return this.#fixed(1, (b) => b.writeInt8(value));
  }

  bool(value) {
    return this.int8(value ? 1 : 0);
  }

  int16(value) {
    return this.#fixed(2, (b) => b.writeInt16BE(value));
  }

  int32(value) {
    return this.#fixed(4, (b) => b.writeInt32BE(value));
  }

  int64(value) {
    return this.#fixed(8, (b) => b.writeBigInt64BE(BigInt(value)));
  }

  bytes(bytes) {
    this.#chunks.push(Buffer.from(bytes));
    return this;
  }

  uuid(uuid) {
    return this.bytes(uuid);
  }

  unsignedVarint(value) {
    const out = [];
    while (value > 0x7f) {
      out.push((value & 0x7f) | 0x80);
      value = Math.floor(value / 128);
    }
    out.push(value);
    this.#chunks.push(Buffer.from(out));
    return this;
  }

  compactString(text) {
    if (text === null) return this.unsignedVarint(0);
    const bytes = Buffer.from(text, "utf8");
    return this.unsignedVarint(bytes.length + 1).bytes(bytes);
  }

  /** COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1. */
  compactBytes(bytes) {
    if (bytes === null) return this.unsignedVarint(0);
    return this.unsignedVarint(bytes.length + 1).bytes(bytes);
  }

  compactArray(items, writeItem) {
    this.unsignedVarint(items.length + 1);
    for (const item of items) writeItem(item);
    return this;
  }

  compactInt32Array(items) {
    return this.compactArray(items, (item) => this.int32(item));
  }

  /** An empty set of tagged fields, which ends every flexible-version structure. */
  emptyTaggedFields() {
    return this.unsignedVarint(0);
  }

  toBuffer() {
    return Buffer.concat(this.#chunks);
  }
}
