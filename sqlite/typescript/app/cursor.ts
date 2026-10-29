// Big-endian ints and SQLite varints.
export class Cursor {
  readonly data: Uint8Array;
  position: number;

  constructor(data: Uint8Array, position: number) {
    this.data = data;
    this.position = position;
  }

  u8(): number {
    return this.data[this.position++]!;
  }

  u16(): number {
    return (this.u8() << 8) | this.u8();
  }

  // Multiply instead of shift so the top bit doesn't make it negative.
  u32(): number {
    return this.u16() * 0x10000 + this.u16();
  }

  signed(bytes: number): bigint {
    let value = 0n;
    for (let i = 0; i < bytes; i++) {
      value = (value << 8n) | BigInt(this.u8());
    }
    return BigInt.asIntN(bytes * 8, value);
  }

  // 1-9 bytes: the first eight carry 7 bits each with a continuation bit;
  // a ninth byte contributes all 8 bits.
  varint(): bigint {
    // Fast path: 7 bytes = 49 bits, exact in a double.
    let small = 0;
    for (let i = 0; i < 7; i++) {
      const b = this.u8();
      small = small * 128 + (b & 0x7f);
      if ((b & 0x80) === 0) {
        return BigInt(small);
      }
    }
    const b = this.u8();
    const value = (BigInt(small) << 7n) | BigInt(b & 0x7f);
    if ((b & 0x80) === 0) {
      return value;
    }
    return BigInt.asIntN(64, (value << 8n) | BigInt(this.u8()));
  }

  take(length: number): Uint8Array {
    const bytes = this.data.slice(this.position, this.position + length);
    this.position += length;
    return bytes;
  }
}
