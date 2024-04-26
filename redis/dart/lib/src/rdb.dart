import 'dart:io';
import 'dart:typed_data';

import 'database.dart';
import 'resp.dart';

class RdbFormatError implements Exception {
  RdbFormatError(this.message);
  final String message;

  @override
  String toString() => 'RDB error: $message';
}

/// Reads RDB snapshots. Only string values are supported, which covers the
/// challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
class Rdb {
  Rdb._(this._data) : _view = ByteData.sublistView(_data);

  static const _metadata = 0xFA;
  static const _resizeDb = 0xFB;
  static const _expireMillis = 0xFC;
  static const _expireSeconds = 0xFD;
  static const _selectDb = 0xFE;
  static const _end = 0xFF;
  static const _stringValue = 0x00;

  final Uint8List _data;
  final ByteData _view;
  int _pos = 0;

  /// A missing file just means we start out empty.
  static void loadFile(String path, Database db) {
    if (FileSystemEntity.isFileSync(path)) {
      load(File(path).readAsBytesSync(), db);
    }
  }

  static void load(Uint8List data, Database db) => Rdb._(data)._readInto(db);

  void _readInto(Database db) {
    if (_data.length < 9 || !latin1String(_data, 0, 9).startsWith('REDIS')) {
      throw RdbFormatError('not an RDB file');
    }
    _pos = 9;

    int? expiresAt;
    while (_pos < _data.length) {
      final opcode = _byte();
      switch (opcode) {
        case _metadata:
          _readString(); // name
          _readString(); // value
        case _selectDb:
          _readLength();
        case _resizeDb:
          _readLength(); // how many keys
          _readLength(); // how many of them expire
        case _expireSeconds:
          expiresAt = _view.getUint32(_take(4), Endian.little) * 1000;
        case _expireMillis:
          expiresAt = _view.getInt64(_take(8), Endian.little);
        case _end:
          return; // a checksum follows, which we don't bother checking
        case _stringValue:
          final key = _readString();
          final value = _readString();
          if (expiresAt == null || expiresAt > nowMillis()) {
            db.put(key, value);
            db.expireAt(key, expiresAt);
          }
          expiresAt = null;
        default:
          throw RdbFormatError('unsupported RDB value type $opcode');
      }
    }
  }

  int _byte() {
    if (_pos >= _data.length) {
      throw RdbFormatError('unexpected end of file');
    }
    return _data[_pos++];
  }

  /// Reserves [count] bytes and returns where they start.
  int _take(int count) {
    if (_pos + count > _data.length) {
      throw RdbFormatError('unexpected end of file');
    }
    final at = _pos;
    _pos += count;
    return at;
  }

  /// The top two bits of the first byte say how the length is stored: 6 bits,
  /// 14 bits, or a full 4 bytes. 0b11 means it's not a length at all but one of
  /// the special string encodings, which _readString deals with.
  int _readLength() {
    final first = _byte();
    switch (first >> 6) {
      case 0:
        return first & 0x3F;
      case 1:
        return ((first & 0x3F) << 8) | _byte();
      case 2:
        return _view.getInt32(_take(4), Endian.big);
      default:
        throw RdbFormatError('expected a length but found encoding ${first & 0x3F}');
    }
  }

  String _readString() {
    if (_pos >= _data.length) {
      throw RdbFormatError('unexpected end of file');
    }
    final first = _data[_pos];
    if (first >> 6 == 3) {
      _pos++;
      // Small numbers are stored as little-endian integers rather than text.
      switch (first & 0x3F) {
        case 0:
          return _view.getInt8(_take(1)).toString();
        case 1:
          return _view.getInt16(_take(2), Endian.little).toString();
        case 2:
          return _view.getInt32(_take(4), Endian.little).toString();
        default:
          throw RdbFormatError("LZF-compressed strings aren't supported");
      }
    }
    final length = _readLength();
    if (length < 0) {
      throw RdbFormatError('negative string length');
    }
    final at = _take(length);
    return latin1String(_data, at, at + length);
  }
}
