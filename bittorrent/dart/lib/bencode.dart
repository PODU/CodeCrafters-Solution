import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

/// Bencode, the format torrent files and trackers use. Decoded values are:
///   strings      -> Uint8List (they're often binary, like piece hashes)
///   integers     -> int
///   lists        -> List<Object>
///   dictionaries -> SplayTreeMap<String, Object>, keys in Latin-1 so every byte survives
///
/// Dictionaries are sorted maps, so re-encoding gives back the exact bytes. The
/// info hash depends on that.
class Bencode {
  final Uint8List _data;
  int _position = 0;

  Bencode._(this._data);

  static final _integer = RegExp(r'^[+-]?[0-9]+$');

  static Object decode(List<int> data) {
    final decoder = Bencode._(_asBytes(data));
    final value = decoder._next();
    if (decoder._position != decoder._data.length) {
      throw FormatException(
          'trailing data after bencoded value at byte ${decoder._position}');
    }
    return value;
  }

  /// Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it.
  static (Object, int) decodePrefix(List<int> data) {
    final decoder = Bencode._(_asBytes(data));
    return (decoder._next(), decoder._position);
  }

  static Uint8List _asBytes(List<int> data) =>
      data is Uint8List ? data : Uint8List.fromList(data);

  int _peek() {
    if (_position >= _data.length) {
      throw const FormatException('unexpected end of bencoded data');
    }
    return _data[_position];
  }

  Object _next() {
    final type = _peek();
    if (type == 0x69 /* i */) {
      _position++;
      return _parseInt(_readUntil(0x65 /* e */));
    }
    if (type == 0x6C /* l */) {
      _position++;
      final list = <Object>[];
      while (_peek() != 0x65) {
        list.add(_next());
      }
      _position++;
      return list;
    }
    if (type == 0x64 /* d */) {
      _position++;
      final dictionary = SplayTreeMap<String, Object>();
      while (_peek() != 0x65) {
        final key = _next();
        if (key is! Uint8List) {
          throw FormatException('dictionary key at byte $_position is not a string');
        }
        dictionary[latin1.decode(key)] = _next();
      }
      _position++;
      return dictionary;
    }
    if (type >= 0x30 && type <= 0x39) {
      final length = _parseInt(_readUntil(0x3A /* : */));
      if (_position + length > _data.length) {
        throw const FormatException('string runs past the end of the data');
      }
      final string = Uint8List.fromList(
          Uint8List.sublistView(_data, _position, _position + length));
      _position += length;
      return string;
    }
    throw FormatException(
        "unexpected byte '${String.fromCharCode(type)}' at position $_position");
  }

  int _parseInt(String text) {
    if (!_integer.hasMatch(text)) {
      throw FormatException('For input string: "$text"');
    }
    return int.parse(text);
  }

  String _readUntil(int terminator) {
    final start = _position;
    while (_peek() != terminator) {
      _position++;
    }
    return String.fromCharCodes(_data, start, _position++);
  }

  static Uint8List encode(Object value) {
    final out = BytesBuilder(copy: false);
    _write(value, out);
    return out.takeBytes();
  }

  static void _write(Object value, BytesBuilder out) {
    if (value is Uint8List) {
      out.add(ascii.encode('${value.length}:'));
      out.add(value);
    } else if (value is String) {
      _write(latin1.encode(value), out);
    } else if (value is int) {
      out.add(ascii.encode('i${value}e'));
    } else if (value is List) {
      out.addByte(0x6C);
      for (final item in value) {
        _write(item as Object, out);
      }
      out.addByte(0x65);
    } else if (value is Map) {
      out.addByte(0x64);
      // Bencode wants keys in byte order. Latin-1 strings compare by code unit, which is the byte.
      final keys = value.keys.cast<String>().toList()..sort();
      for (final key in keys) {
        _write(key, out);
        _write(value[key] as Object, out);
      }
      out.addByte(0x65);
    } else {
      throw ArgumentError("can't bencode a ${value.runtimeType}");
    }
  }
}
