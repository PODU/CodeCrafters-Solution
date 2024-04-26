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
import 'stream.dart';

class StreamCommands {
  StreamCommands(this._db, this._blocking);

  final Database _db;
  final Blocking _blocking;

  void register(Map<String, Handler> handlers) {
    handlers['XADD'] = _add;
    handlers['XRANGE'] = _range;
    handlers['XREAD'] = _read;
  }

  Uint8List _add(Client client, List<String> args) {
    final key = args[1];
    final fields = args.sublist(3);
    if (fields.isEmpty || fields.length.isOdd) {
      throw RangeError('XADD needs field value pairs');
    }

    var stream = _db.getAs<RedisStream>(key);
    // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    final id = _nextId(args[2], stream?.lastId ?? StreamId.zero);
    if (stream == null) {
      stream = RedisStream();
      _db.put(key, stream);
    }
    stream.entries.add(StreamEntry(id, fields));
    stream.lastId = id;
    _db.touch(key);
    return Resp.bulk(id.toString());
  }

  /// Handles the three ways to give an ID: 5-3, 5-* and *.
  static StreamId _nextId(String requested, StreamId last) {
    StreamId id;
    if (requested == '*') {
      final millis = math.max(nowMillis(), last.millis);
      id = StreamId(millis, millis == last.millis ? last.sequence + 1 : 0);
    } else {
      final dash = requested.indexOf('-');
      final millis = _parsePart(dash < 0 ? requested : requested.substring(0, dash));
      final sequence = dash < 0 ? '0' : requested.substring(dash + 1);
      if (sequence == '*') {
        // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
        final next = millis == last.millis ? last.sequence + 1 : (millis == 0 ? 1 : 0);
        id = StreamId(millis, next);
      } else {
        id = StreamId(millis, _parsePart(sequence));
      }
    }

    if (id.compareTo(StreamId.zero) == 0) {
      throw const CommandError('ERR The ID specified in XADD must be greater than 0-0');
    }
    if (id.compareTo(last) <= 0) {
      throw const CommandError(
          'ERR The ID specified in XADD is equal or smaller than the target stream top item');
    }
    return id;
  }

  Uint8List _range(Client client, List<String> args) {
    final stream = _db.getAs<RedisStream>(args[1]);
    final start = _parseBound(args[2], isEnd: false);
    final end = _parseBound(args[3], isEnd: true);
    if (stream == null) {
      return Resp.emptyArray;
    }
    return Resp.array([
      for (final entry in stream.entries)
        if (entry.id.compareTo(start) >= 0 && entry.id.compareTo(end) <= 0) _encode(entry),
    ]);
  }

  /// XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ...
  FutureOr<Uint8List?> _read(Client client, List<String> args) {
    int? blockMillis;
    var streamsAt = -1;
    for (var i = 1; i < args.length && streamsAt < 0; i++) {
      switch (args[i].toUpperCase()) {
        case 'BLOCK':
          blockMillis = parseLong(args[++i]);
        case 'COUNT':
          i++; // accepted, but we always return everything
        case 'STREAMS':
          streamsAt = i;
        default:
          throw const CommandError('ERR syntax error');
      }
    }
    final remaining = args.length - streamsAt - 1;
    if (streamsAt < 0 || remaining == 0 || remaining.isOdd) {
      throw const CommandError(
          "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.");
    }

    final count = remaining ~/ 2;
    final keys = args.sublist(streamsAt + 1, streamsAt + 1 + count);
    final after = <StreamId>[];
    for (var i = 0; i < count; i++) {
      final id = args[streamsAt + 1 + count + i];
      // $ means "only what arrives from now on", so pin it to today's last ID.
      if (id == '\$') {
        after.add(_db.getAs<RedisStream>(keys[i])?.lastId ?? StreamId.zero);
      } else {
        after.add(_parseBound(id, isEnd: false));
      }
    }

    Uint8List? check() {
      final found = _newEntries(keys, after);
      return found.isEmpty ? null : Resp.array(found);
    }

    if (blockMillis == null) {
      return check() ?? Resp.nullArray;
    }
    return _blocking.block(
      client,
      timeoutMillis: blockMillis == 0 ? null : timerMillis(blockMillis.toDouble()),
      check: check,
      onTimeout: () => Resp.nullArray,
    );
  }

  List<Uint8List> _newEntries(List<String> keys, List<StreamId> after) {
    final result = <Uint8List>[];
    for (var i = 0; i < keys.length; i++) {
      final stream = _db.getAs<RedisStream>(keys[i]);
      if (stream == null) {
        continue;
      }
      final entries = [
        for (final entry in stream.entries)
          if (entry.id.compareTo(after[i]) > 0) _encode(entry),
      ];
      if (entries.isNotEmpty) {
        result.add(Resp.array([Resp.bulk(keys[i]), Resp.array(entries)]));
      }
    }
    return result;
  }

  /// Range ends: - and + for the very start and end, and a bare time means all of its sequences.
  static StreamId _parseBound(String text, {required bool isEnd}) {
    if (text == '-') {
      return StreamId.zero;
    }
    if (text == '+') {
      return StreamId.max;
    }
    final dash = text.indexOf('-');
    if (dash < 0) {
      return StreamId(_parsePart(text), isEnd ? StreamId.max.sequence : 0);
    }
    return StreamId(_parsePart(text.substring(0, dash)), _parsePart(text.substring(dash + 1)));
  }

  static int _parsePart(String text) {
    try {
      final value = parseLong(text);
      if (value >= 0) {
        return value;
      }
    } on FormatException {
      // falls through to the error below
    }
    throw const CommandError('ERR Invalid stream ID specified as stream command argument');
  }

  static Uint8List _encode(StreamEntry entry) =>
      Resp.array([Resp.bulk(entry.id.toString()), Resp.bulkArray(entry.fields)]);
}
