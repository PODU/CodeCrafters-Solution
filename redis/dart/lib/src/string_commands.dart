import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'database.dart';
import 'handler.dart';
import 'numbers.dart';
import 'resp.dart';

/// Plain string keys, plus the commands that work on any key.
class StringCommands {
  StringCommands(this._db);

  final Database _db;

  void register(Map<String, Handler> handlers) {
    handlers['SET'] = _set;
    handlers['GET'] = (client, args) => Resp.bulk(_db.getAs<String>(args[1]));
    handlers['DEL'] = _del;
    handlers['INCR'] = _incr;
    handlers['TYPE'] = (client, args) => Resp.simple(_db.typeOf(args[1]));
    handlers['KEYS'] = _keys;
  }

  Uint8List _set(Client client, List<String> args) {
    final key = args[1];
    int? deadline;
    for (var i = 3; i < args.length; i++) {
      switch (args[i].toUpperCase()) {
        case 'EX':
          deadline = nowMillis() + parseLong(args[++i]) * 1000;
        case 'PX':
          deadline = nowMillis() + parseLong(args[++i]);
        default:
          throw const CommandError('ERR syntax error');
      }
    }
    _db.put(key, args[2]);
    _db.expireAt(key, deadline);
    return Resp.ok;
  }

  Uint8List _del(Client client, List<String> args) {
    if (args.length < 2) {
      throw RangeError('DEL needs a key');
    }
    var removed = 0;
    for (final key in args.sublist(1)) {
      if (_db.remove(key)) {
        removed++;
      }
    }
    return Resp.integer(removed);
  }

  Uint8List _incr(Client client, List<String> args) {
    final key = args[1];
    final current = _db.getAs<String>(key);
    int value;
    try {
      final before = current == null ? 0 : parseLong(current);
      if (before == 9223372036854775807) {
        throw const FormatException('overflow');
      }
      value = before + 1;
    } on FormatException {
      throw const CommandError('ERR value is not an integer or out of range');
    }
    _db.put(key, value.toString());
    return Resp.integer(value);
  }

  Uint8List _keys(Client client, List<String> args) {
    final pattern = _globToRegex(args[1]);
    return Resp.bulkArray([
      for (final key in _db.keys())
        if (pattern.hasMatch(key)) key,
    ]);
  }

  /// Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape.
  static RegExp _globToRegex(String glob) {
    final regex = StringBuffer();
    for (var i = 0; i < glob.length; i++) {
      final c = glob[i];
      switch (c) {
        case '*':
          regex.write('.*');
        case '?':
          regex.write('.');
        case '[':
          final close = glob.indexOf(']', i + 1);
          if (close < 0) {
            regex.write(r'\[');
          } else {
            final set = glob.substring(i + 1, close).replaceAll(r'\', r'\\');
            regex
              ..write('[')
              ..write(set.startsWith('^') ? '\\$set' : set)
              ..write(']');
            i = close;
          }
        case r'\':
          if (i + 1 < glob.length) {
            i++;
            regex.write(RegExp.escape(glob[i]));
          }
        default:
          regex.write(RegExp.escape(c));
      }
    }
    return RegExp('^(?:$regex)\$', dotAll: true);
  }
}
