import 'dart:typed_data';

import 'numbers.dart';
import 'resp.dart';

class ProtocolError implements Exception {
  ProtocolError(this.message);
  final String message;

  @override
  String toString() => 'protocol error: $message';
}

/// One command, plus how many bytes it took up on the wire (for replication offsets).
class ParsedCommand {
  ParsedCommand(this.args, this.length);
  final List<String> args;
  final int length;
}

/// Collects bytes off a connection and cuts complete commands out of them.
/// TCP hands us arbitrary chunks, so a command can arrive in many pieces,
/// and one chunk can hold several commands.
class RespParser {
  Uint8List _buf = Uint8List(16 * 1024);
  int _start = 0;
  int _end = 0;

  void add(List<int> chunk) {
    final n = chunk.length;
    if (n == 0) {
      return;
    }
    if (_end + n > _buf.length) {
      final live = _end - _start;
      var capacity = _buf.length;
      while (capacity < live + n) {
        capacity *= 2;
      }
      final target = capacity == _buf.length ? _buf : Uint8List(capacity);
      target.setRange(0, live, _buf, _start);
      _buf = target;
      _start = 0;
      _end = live;
    }
    _buf.setRange(_end, _end + n, chunk);
    _end += n;
  }

  /// The next complete command, or null if more bytes are needed.
  ParsedCommand? next() {
    if (_start >= _end) {
      return null;
    }
    var pos = _start;
    final lineEnd = _indexOfNewline(pos);
    if (lineEnd < 0) {
      return null;
    }

    if (_buf[pos] != 0x2A /* * */) {
      // An "inline" command, which is what you get from typing into telnet or nc.
      final words = _splitWords(_line(pos, lineEnd));
      return _consume(words, lineEnd + 1);
    }

    final count = _number(_line(pos + 1, lineEnd));
    if (count < 0) {
      throw ProtocolError('negative array length');
    }
    pos = lineEnd + 1;
    final args = <String>[];
    for (var i = 0; i < count; i++) {
      if (pos >= _end) {
        return null;
      }
      if (_buf[pos] != 0x24 /* $ */) {
        throw ProtocolError("expected '\$' but got ${_buf[pos]}");
      }
      final headerEnd = _indexOfNewline(pos);
      if (headerEnd < 0) {
        return null;
      }
      final length = _number(_line(pos + 1, headerEnd));
      if (length < 0) {
        throw ProtocolError('negative bulk length');
      }
      pos = headerEnd + 1;
      if (_end - pos < length + 2) {
        return null;
      }
      args.add(latin1String(_buf, pos, pos + length));
      pos += length + 2; // the value, then its \r\n
    }
    return _consume(args, pos);
  }

  /// One line without its line ending, as used during the replica handshake.
  String? readLine() {
    final lineEnd = _indexOfNewline(_start);
    if (lineEnd < 0) {
      return null;
    }
    final line = _line(_start, lineEnd);
    _advanceTo(lineEnd + 1);
    return line;
  }

  /// The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n.
  Uint8List? readSnapshot() {
    if (_start >= _end) {
      return null;
    }
    if (_buf[_start] != 0x24) {
      throw ProtocolError("expected '\$' but got ${_buf[_start]}");
    }
    final headerEnd = _indexOfNewline(_start);
    if (headerEnd < 0) {
      return null;
    }
    final length = _number(_line(_start + 1, headerEnd));
    if (length < 0) {
      throw ProtocolError('negative snapshot length');
    }
    final from = headerEnd + 1;
    if (_end - from < length) {
      return null;
    }
    final data = Uint8List.fromList(Uint8List.sublistView(_buf, from, from + length));
    _advanceTo(from + length);
    return data;
  }

  ParsedCommand _consume(List<String> args, int newStart) {
    final length = newStart - _start;
    _advanceTo(newStart);
    return ParsedCommand(args, length);
  }

  void _advanceTo(int position) {
    _start = position;
    if (_start >= _end) {
      _start = 0;
      _end = 0;
    }
  }

  int _indexOfNewline(int from) {
    for (var i = from; i < _end; i++) {
      if (_buf[i] == 10) {
        return i;
      }
    }
    return -1;
  }

  /// The bytes from [from] up to the '\n' at [newline], minus a trailing '\r'.
  String _line(int from, int newline) {
    var end = newline;
    if (end > from && _buf[end - 1] == 13) {
      end--;
    }
    return latin1String(_buf, from, end);
  }

  static int _number(String text) {
    try {
      return parseInt32(text);
    } on FormatException {
      throw ProtocolError('bad length "$text"');
    }
  }

  static final _whitespace = RegExp('[ \\t\\n\\x0B\\f\\r]+');

  /// Java's trim() then split("\\s+"), dropping empty words.
  static List<String> _splitWords(String line) {
    var from = 0;
    var to = line.length;
    while (from < to && line.codeUnitAt(from) <= 0x20) {
      from++;
    }
    while (to > from && line.codeUnitAt(to - 1) <= 0x20) {
      to--;
    }
    return line
        .substring(from, to)
        .split(_whitespace)
        .where((word) => word.isNotEmpty)
        .toList();
  }
}
