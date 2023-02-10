/**
 * Reads big-endian numbers and SQLite varints out of a Buffer, moving forward as it goes.
 *
 * Integers that can need all 64 bits (varints and record integers) come back as
 * BigInt. A Number is only exact up to 2^53, and rowids can go up to 2^63 - 1.
 */
export class Cursor {
  constructor(data, position) {
    this.data = data;
    this.position = position;
  }

  u8() {
    return this.data[this.position++];
  }

  u16() {
    return (this.u8() << 8) | this.u8();
  }

  /** Multiplies rather than shifts, since << would make anything from 2^31 up negative. */
  u32() {
    return this.u16() * 0x10000 + this.u16();
  }

  /** A signed big-endian integer of 1 to 8 bytes, as used in records. */
  signed(bytes) {
    if (bytes === 8) {
      const value = this.data.readBigInt64BE(this.position);
      this.position += 8;
      return value;
    }
    // Up to 6 bytes is 48 bits, which a Number holds exactly.
    let value = (this.u8() << 24) >> 24; // the first byte keeps its sign
    for (let i = 1; i < bytes; i++) {
      value = value * 256 + this.u8();
    }
    return BigInt(value);
  }

  /**
   * A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
   * uses its high bit to say "more follows". A ninth byte, if there is one,
   * gives all 8 of its bits.
   */
  varint() {
    // Most varints are short, so start out with a Number: seven bytes is 49 bits, which it holds exactly.
    let value = 0;
    for (let i = 0; i < 7; i++) {
      const b = this.u8();
      value = value * 128 + (b & 0x7f);
      if ((b & 0x80) === 0) {
        return BigInt(value);
      }
    }
    let big = BigInt(value);
    const b = this.u8();
    big = (big << 7n) | BigInt(b & 0x7f);
    if ((b & 0x80) === 0) {
      return big;
    }
    big = (big << 8n) | BigInt(this.u8());
    return BigInt.asIntN(64, big); // nine bytes make 64 bits, and the top one is the sign
  }

  /** The next length bytes. It's a view into the same memory, not a copy. */
  take(length) {
    const bytes = this.data.subarray(this.position, this.position + length);
    this.position += length;
    return bytes;
  }
}
