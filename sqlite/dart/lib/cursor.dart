import 'dart:typed_data';

/// Reads big-endian numbers and SQLite varints out of a byte array, moving forward as it goes.
class Cursor {
  Cursor(this.data, this.position);

  final Uint8List data;
  int position;

  int u8() => data[position++];

  int u16() => (u8() << 8) | u8();

  int u32() => (u16() << 16) | u16();

  /// A signed big-endian integer of 1 to 8 bytes, as used in records.
  int signed(int bytes) {
    var value = data[position++].toSigned(8); // the first byte keeps its sign
    for (var i = 1; i < bytes; i++) {
      value = (value << 8) | u8();
    }
    return value;
  }

  /// A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
  /// uses its high bit to say "more follows". A ninth byte, if there is one,
  /// gives all 8 of its bits. Dart's ints are 64 bits, so that last shift
  /// wraps around just as SQLite's does.
  int varint() {
    var value = 0;
    for (var i = 0; i < 8; i++) {
      final b = u8();
      value = (value << 7) | (b & 0x7F);
      if ((b & 0x80) == 0) {
        return value;
      }
    }
    return (value << 8) | u8();
  }

  Uint8List take(int length) {
    final bytes = data.sublist(position, position + length);
    position += length;
    return bytes;
  }
}
