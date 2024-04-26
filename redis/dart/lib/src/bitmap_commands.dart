import 'dart:math' as math;
import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'database.dart';
import 'handler.dart';
import 'numbers.dart';
import 'resp.dart';

/// Bitmaps aren't a type of their own. They're ordinary strings read and written
/// one bit at a time, and bit 0 is the highest bit of the first byte.
class BitmapCommands {
  BitmapCommands(this._db);

  // Real Redis stops at 512MB strings, which is 2^32 bits.
  static const int _maxOffset = 0xFFFFFFFF;

  final Database _db;

  void register(Map<String, Handler> handlers) {
    handlers['SETBIT'] = _setBit;
    handlers['GETBIT'] = _getBit;
    handlers['STRLEN'] = (client, args) => Resp.integer(_bytesOf(args[1]).length);
    handlers['BITCOUNT'] = _bitCount;
    handlers['BITOP'] = _bitOp;
  }

  Uint8List _setBit(Client client, List<String> args) {
    final key = args[1];
    final offset = _parseOffset(args[2]);
    final bit = args[3];
    if (bit != '0' && bit != '1') {
      throw const CommandError('ERR bit is not an integer or out of range');
    }

    var bytes = _bytesOf(key);
    final index = offset >>> 3;
    if (index >= bytes.length) {
      final grown = Uint8List(index + 1); // new bytes come in as zeros
      grown.setRange(0, bytes.length, bytes);
      bytes = grown;
    }
    final mask = 0x80 >>> (offset & 7);
    final previous = (bytes[index] & mask) != 0 ? 1 : 0;
    if (bit == '1') {
      bytes[index] |= mask;
    } else {
      bytes[index] &= ~mask & 0xFF;
    }
    _db.put(key, latin1String(bytes));
    return Resp.integer(previous);
  }

  Uint8List _getBit(Client client, List<String> args) {
    final bytes = _bytesOf(args[1]);
    final offset = _parseOffset(args[2]);
    final index = offset >>> 3;
    if (index >= bytes.length) {
      return Resp.integer(0);
    }
    return Resp.integer((bytes[index] & (0x80 >>> (offset & 7))) != 0 ? 1 : 0);
  }

  Uint8List _bitCount(Client client, List<String> args) {
    final bytes = _bytesOf(args[1]);
    var start = 0;
    var end = bytes.length - 1;
    if (args.length >= 4) {
      // Byte positions, inclusive, and negative ones count back from the end.
      start = _clamp(parseLong(args[2]), bytes.length);
      end = math.min(_clamp(parseLong(args[3]), bytes.length), bytes.length - 1);
    }

    var count = 0;
    for (var i = start; i <= end; i++) {
      count += _popCount(bytes[i]);
    }
    return Resp.integer(count);
  }

  Uint8List _bitOp(Client client, List<String> args) {
    final operation = args[1].toUpperCase();
    final destination = args[2];
    final sources = args.sublist(3);
    if (sources.isEmpty) {
      throw RangeError('BITOP needs a source key');
    }
    if (operation == 'NOT' && sources.length != 1) {
      throw const CommandError('ERR BITOP NOT must be called with a single source key.');
    }

    final inputs = [for (final source in sources) _bytesOf(source)];
    final length = inputs.fold<int>(0, (longest, input) => math.max(longest, input.length));
    final result = Uint8List(length);
    for (var i = 0; i < length; i++) {
      // Shorter inputs act as if they were padded out with zero bytes.
      var combined = _byteAt(inputs[0], i);
      for (final input in inputs.skip(1)) {
        final b = _byteAt(input, i);
        combined = switch (operation) {
          'AND' => combined & b,
          'OR' => combined | b,
          'XOR' => combined ^ b,
          _ => throw const CommandError('ERR syntax error'),
        };
      }
      result[i] = operation == 'NOT' ? ~combined & 0xFF : combined;
    }

    if (length == 0) {
      _db.remove(destination);
    } else {
      _db.put(destination, latin1String(result));
      _db.expireAt(destination, null);
    }
    return Resp.integer(length);
  }

  Uint8List _bytesOf(String key) {
    final value = _db.getAs<String>(key);
    return value == null ? Uint8List(0) : latin1Bytes(value);
  }

  static int _byteAt(Uint8List bytes, int index) => index < bytes.length ? bytes[index] : 0;

  static int _popCount(int b) {
    var count = 0;
    while (b != 0) {
      count += b & 1;
      b >>= 1;
    }
    return count;
  }

  static int _clamp(int index, int length) {
    if (index < 0) {
      index += length;
    }
    return math.max(0, math.min(index, 0x7FFFFFFF));
  }

  static int _parseOffset(String text) {
    try {
      final offset = parseLong(text);
      if (offset >= 0 && offset <= _maxOffset) {
        return offset;
      }
    } on FormatException {
      // falls through to the error below
    }
    throw const CommandError('ERR bit offset is not an integer or out of range');
  }
}
