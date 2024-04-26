import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'blocking.dart';
import 'client.dart';
import 'command_error.dart';
import 'database.dart';
import 'handler.dart';
import 'numbers.dart';
import 'resp.dart';

class ListCommands {
  ListCommands(this._db, this._blocking, this._writeLog);

  final Database _db;
  final Blocking _blocking;
  final void Function(List<String> command) _writeLog;

  // Clients blocked in BLPOP, per key, in the order they started waiting.
  // Whoever has waited longest gets the next element.
  final Map<String, List<Object>> _waiting = {};

  void register(Map<String, Handler> handlers) {
    handlers['RPUSH'] = (client, args) => _push(args, atFront: false);
    handlers['LPUSH'] = (client, args) => _push(args, atFront: true);
    handlers['LRANGE'] = _range;
    handlers['LLEN'] = (client, args) => Resp.integer(_list(args[1])?.length ?? 0);
    handlers['LPOP'] = _pop;
    handlers['BLPOP'] = _blockingPop;
  }

  Uint8List _push(List<String> args, {required bool atFront}) {
    final key = args[1];
    final values = args.sublist(2);
    if (values.isEmpty) {
      throw RangeError('nothing to push');
    }

    var list = _list(key);
    if (list == null) {
      list = <String>[];
      _db.put(key, list);
    }
    for (final value in values) {
      if (atFront) {
        list.insert(0, value); // so LPUSH a b c gives c b a, like Redis
      } else {
        list.add(value);
      }
    }
    _db.touch(key);
    return Resp.integer(list.length);
  }

  Uint8List _range(Client client, List<String> args) {
    final list = _list(args[1]);
    if (list == null) {
      return Resp.emptyArray;
    }
    final bounds = resolveRange(parseLong(args[2]), parseLong(args[3]), list.length);
    return bounds == null ? Resp.emptyArray : Resp.bulkArray(list.sublist(bounds.$1, bounds.$2 + 1));
  }

  Uint8List _pop(Client client, List<String> args) {
    final key = args[1];
    final list = _list(key);
    if (args.length < 3) {
      return Resp.bulk(list == null ? null : _removeFirst(key, list, 1).first);
    }

    final count = parseInt32(args[2]);
    if (count < 0) {
      throw const CommandError('ERR value is out of range, must be positive');
    }
    return list == null ? Resp.nullArray : Resp.bulkArray(_removeFirst(key, list, count));
  }

  FutureOr<Uint8List?> _blockingPop(Client client, List<String> args) {
    final keys = args.sublist(1, args.length - 1);
    if (keys.isEmpty) {
      throw RangeError('BLPOP needs a key');
    }
    final seconds = parseDouble(args.last);
    if (seconds == null) {
      throw const CommandError('ERR timeout is not a float or out of range');
    }
    if (seconds < 0) {
      throw const CommandError('ERR timeout is negative');
    }

    final ticket = Object();
    for (final key in keys) {
      _waiting.putIfAbsent(key, () => <Object>[]).add(ticket);
    }
    return _blocking.block(
      client,
      timeoutMillis: seconds == 0 ? null : timerMillis(seconds * 1000),
      check: () {
        for (final key in keys) {
          final list = _list(key);
          final queue = _waiting[key];
          if (list != null && queue != null && queue.isNotEmpty && identical(queue.first, ticket)) {
            final value = _removeFirst(key, list, 1).first;
            // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
            _writeLog(['LPOP', key]);
            return Resp.bulkArray([key, value]);
          }
        }
        return null;
      },
      onTimeout: () => Resp.nullArray,
      onFinish: () {
        for (final key in keys) {
          final queue = _waiting[key];
          if (queue != null) {
            queue.remove(ticket);
            if (queue.isEmpty) {
              _waiting.remove(key);
            }
          }
        }
      },
    );
  }

  List<String> _removeFirst(String key, List<String> list, int count) {
    final taken = list.sublist(0, math.min(count, list.length));
    list.removeRange(0, taken.length);
    if (list.isEmpty) {
      _db.remove(key); // Redis never keeps an empty list around
    } else {
      _db.touch(key);
    }
    return taken;
  }

  List<String>? _list(String key) => _db.getAs<List<String>>(key);
}

/// Turns Redis-style inclusive start and stop indexes, where negative values
/// count back from the end, into real ones. Null means the range is empty.
(int, int)? resolveRange(int start, int stop, int length) {
  if (start < 0) {
    start = math.max(0, length + start);
  }
  if (stop < 0) {
    stop = length + stop;
  }
  stop = math.min(stop, length - 1);
  if (start >= length || start > stop) {
    return null;
  }
  return (start, stop);
}
