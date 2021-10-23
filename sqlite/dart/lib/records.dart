import 'dart:typed_data';

import 'cursor.dart';
import 'database.dart';

/// The record format, which is how SQLite stores a row: a header listing each
/// column's "serial type", then the column values back to back.
/// https://www.sqlite.org/fileformat.html#record_format
///
/// Values come back as null, int, double, String or Uint8List.
abstract final class Records {
  static List<Object?> decode(Uint8List payload, TextEncoding textEncoding) {
    final header = Cursor(payload, 0);
    final headerSize = header.varint(); // this count includes the varint itself
    final serialTypes = <int>[];
    while (header.position < headerSize) {
      serialTypes.add(header.varint());
    }

    final body = Cursor(payload, headerSize);
    return [for (final serialType in serialTypes) _readValue(body, serialType, textEncoding)];
  }

  static Object? _readValue(Cursor body, int serialType, TextEncoding textEncoding) {
    return switch (serialType) {
      0 => null,
      1 => body.signed(1),
      2 => body.signed(2),
      3 => body.signed(3),
      4 => body.signed(4),
      5 => body.signed(6),
      6 => body.signed(8),
      7 => (ByteData(8)..setInt64(0, body.signed(8))).getFloat64(0),
      8 => 0, // the constants 0 and 1 take no space in the body at all
      9 => 1,
      10 || 11 => throw StateError('reserved serial type $serialType'),
      // From 12 up: even numbers are blobs, odd numbers are text.
      _ when serialType.isEven => body.take((serialType - 12) ~/ 2),
      _ => textEncoding.decode(body.take((serialType - 13) ~/ 2)),
    };
  }
}
