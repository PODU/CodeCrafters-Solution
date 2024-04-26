import 'dart:typed_data';

/// Strings in this server are Latin-1: every code unit is exactly one byte.
/// Clients can send any bytes at all, and this way they come back out untouched.
Uint8List latin1Bytes(String text) {
  final out = Uint8List(text.length);
  for (var i = 0; i < text.length; i++) {
    out[i] = text.codeUnitAt(i); // typed lists keep the low 8 bits
  }
  return out;
}

String latin1String(List<int> bytes, [int start = 0, int? end]) =>
    String.fromCharCodes(bytes, start, end);

/// Builds replies in the Redis wire format.
abstract final class Resp {
  static final Uint8List ok = simple('OK');
  static final Uint8List nullBulk = latin1Bytes('\$-1\r\n');
  static final Uint8List nullArray = latin1Bytes('*-1\r\n');
  static final Uint8List emptyArray = latin1Bytes('*0\r\n');

  static Uint8List simple(String text) => latin1Bytes('+$text\r\n');

  static Uint8List error(String message) => latin1Bytes('-$message\r\n');

  static Uint8List integer(int value) => latin1Bytes(':$value\r\n');

  static Uint8List bulk(String? text) {
    if (text == null) {
      return nullBulk;
    }
    final header = '\$${text.length}\r\n';
    final out = Uint8List(header.length + text.length + 2);
    var at = 0;
    for (var i = 0; i < header.length; i++) {
      out[at++] = header.codeUnitAt(i);
    }
    for (var i = 0; i < text.length; i++) {
      out[at++] = text.codeUnitAt(i);
    }
    out[at++] = 13;
    out[at] = 10;
    return out;
  }

  static Uint8List array(List<Uint8List> items) {
    final out = BytesBuilder(copy: false);
    out.add(latin1Bytes('*${items.length}\r\n'));
    for (final item in items) {
      out.add(item);
    }
    return out.takeBytes();
  }

  /// An array of bulk strings. That's also exactly how a command looks on the wire.
  static Uint8List bulkArray(Iterable<String> items) =>
      array([for (final item in items) bulk(item)]);

  static Uint8List concat(List<Uint8List> parts) {
    final out = BytesBuilder(copy: false);
    for (final part in parts) {
      out.add(part);
    }
    return out.takeBytes();
  }

  static bool isError(Uint8List? reply) =>
      reply != null && reply.isNotEmpty && reply[0] == 0x2D;
}
