import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'database.dart';
import 'handler.dart';
import 'list_commands.dart' show resolveRange;
import 'numbers.dart';
import 'resp.dart';
import 'sorted_set.dart';

class SortedSetCommands {
  SortedSetCommands(this._db);

  final Database _db;

  void register(Map<String, Handler> handlers) {
    handlers['ZADD'] = _add;
    handlers['ZRANK'] = (client, args) {
      final set = _db.getAs<SortedSet>(args[1]);
      final rank = set?.rank(args[2]);
      return rank == null ? Resp.nullBulk : Resp.integer(rank);
    };
    handlers['ZRANGE'] = _range;
    handlers['ZCARD'] = (client, args) => Resp.integer(_db.getAs<SortedSet>(args[1])?.length ?? 0);
    handlers['ZSCORE'] = (client, args) {
      final set = _db.getAs<SortedSet>(args[1]);
      final score = set?.score(args[2]);
      return Resp.bulk(score == null ? null : formatNumber(score));
    };
    handlers['ZREM'] = _remove;
  }

  Uint8List _add(Client client, List<String> args) {
    final key = args[1];
    final pairs = args.sublist(2);
    if (pairs.isEmpty || pairs.length.isOdd) {
      throw RangeError('ZADD needs score member pairs');
    }

    // Parse every score first so a bad one leaves the set untouched.
    final scores = [for (var i = 0; i < pairs.length ~/ 2; i++) _parseScore(pairs[i * 2])];

    var set = _db.getAs<SortedSet>(key);
    if (set == null) {
      set = SortedSet();
      _db.put(key, set);
    }
    var added = 0;
    for (var i = 0; i < scores.length; i++) {
      if (set.add(pairs[i * 2 + 1], scores[i])) {
        added++;
      }
    }
    _db.touch(key);
    return Resp.integer(added);
  }

  Uint8List _range(Client client, List<String> args) {
    final set = _db.getAs<SortedSet>(args[1]);
    if (set == null) {
      return Resp.emptyArray;
    }
    final bounds = resolveRange(parseLong(args[2]), parseLong(args[3]), set.length);
    return bounds == null ? Resp.emptyArray : Resp.bulkArray(set.range(bounds.$1, bounds.$2));
  }

  Uint8List _remove(Client client, List<String> args) {
    final key = args[1];
    final set = _db.getAs<SortedSet>(key);
    if (set == null) {
      return Resp.integer(0);
    }
    var removed = 0;
    for (final member in args.sublist(2)) {
      if (set.remove(member)) {
        removed++;
      }
    }
    if (set.length == 0) {
      _db.remove(key);
    } else if (removed > 0) {
      _db.touch(key);
    }
    return Resp.integer(removed);
  }

  static double _parseScore(String text) {
    switch (text.toLowerCase()) {
      case 'inf' || '+inf':
        return double.infinity;
      case '-inf':
        return double.negativeInfinity;
      default:
        final score = parseDouble(text);
        if (score != null && !score.isNaN) {
          return score;
        }
        throw const CommandError('ERR value is not a valid float');
    }
  }
}
