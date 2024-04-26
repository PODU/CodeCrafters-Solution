import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'acl.dart';
import 'aof.dart';
import 'bitmap_commands.dart';
import 'blocking.dart';
import 'client.dart';
import 'command_error.dart';
import 'config.dart';
import 'database.dart';
import 'geo_commands.dart';
import 'handler.dart';
import 'list_commands.dart';
import 'pubsub.dart';
import 'rdb.dart';
import 'replication.dart';
import 'resp.dart';
import 'server_commands.dart';
import 'sorted_set_commands.dart';
import 'stream_commands.dart';
import 'string_commands.dart';

/// Routes each command to its handler, after the checks that apply to all of them.
class Commands {
  Commands(this.db, this.config) {
    replication = Replication(config, blocking);
    ServerCommands(config, replication).register(_handlers);
    StringCommands(db).register(_handlers);
    BitmapCommands(db).register(_handlers);
    ListCommands(db, blocking, _recordWrite).register(_handlers);
    StreamCommands(db, blocking).register(_handlers);
    SortedSetCommands(db).register(_handlers);
    GeoCommands(db).register(_handlers);
    _pubSub.register(_handlers);
    acl.register(_handlers);
    replication.register(_handlers);
  }

  /// These change data, so they get copied to replicas and the AOF.
  static const Set<String> _writes = {
    'SET', 'DEL', 'INCR', 'RPUSH', 'LPUSH', 'LPOP', 'XADD', //
    'ZADD', 'ZREM', 'GEOADD', 'SETBIT', 'BITOP',
  };

  static const Set<String> _allowedWhileSubscribed = {
    'SUBSCRIBE', 'UNSUBSCRIBE', 'PSUBSCRIBE', 'PUNSUBSCRIBE', 'PING', 'QUIT', 'RESET', //
  };

  final Database db;
  final Config config;
  final Acl acl = Acl();
  final Blocking blocking = Blocking();
  late final Replication replication;
  final PubSub _pubSub = PubSub();
  final Map<String, Handler> _handlers = {};
  Aof? _aof;

  // While replaying the AOF, writes must not be appended to it all over again.
  bool _replaying = false;

  /// Loads the AOF when it's switched on, and the RDB snapshot otherwise.
  void restorePersistedData() {
    if (config.appendOnly) {
      final replayer = Client(null, authenticated: true)..mustNotBlock = true;
      _replaying = true;
      try {
        _aof = Aof.open(config, (command) => _execute(replayer, command));
      } finally {
        _replaying = false;
      }
    } else {
      try {
        Rdb.loadFile(joinPath(config.get('dir')!, config.get('dbfilename')!), db);
      } on Exception catch (e) {
        stderr.writeln('Could not load the RDB file: $e');
      }
    }
  }

  void loadSnapshot(Uint8List snapshot) {
    try {
      Rdb.load(snapshot, db);
    } on Exception catch (e) {
      stderr.writeln('Could not load the snapshot from our master: $e');
    }
  }

  FutureOr<Uint8List?> handle(Client client, List<String> args) {
    final name = args[0].toUpperCase();

    if (!client.authenticated && name != 'AUTH') {
      return Resp.error('NOAUTH Authentication required.');
    }
    if (client.isSubscribed && !_allowedWhileSubscribed.contains(name)) {
      return Resp.error("ERR Can't execute '${args[0].toLowerCase()}'"
          ': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context');
    }

    switch (name) {
      case 'MULTI':
        if (client.inTransaction) {
          return Resp.error('ERR MULTI calls can not be nested');
        }
        client.queuedCommands = [];
        client.transactionRejected = false;
        return Resp.ok;
      case 'EXEC':
        return _exec(client);
      case 'DISCARD':
        if (!client.inTransaction) {
          return Resp.error('ERR DISCARD without MULTI');
        }
        client.queuedCommands = null;
        client.watchedVersions.clear();
        return Resp.ok;
      case 'WATCH':
        return _watch(client, args);
      case 'UNWATCH':
        client.watchedVersions.clear();
        return Resp.ok;
    }

    final queue = client.queuedCommands;
    if (queue != null) {
      if (!_handlers.containsKey(name)) {
        // Redis refuses the whole transaction once a command in it can't even be queued.
        client.transactionRejected = true;
        return Resp.error("ERR unknown command '${args[0]}'");
      }
      queue.add(args);
      return Resp.simple('QUEUED');
    }
    return _execute(client, args);
  }

  /// Commands from our master: no auth, no transactions, and the caller decides what to reply.
  void executeFromMaster(Client master, List<String> args) {
    final result = _execute(master, args);
    if (result is Future<Uint8List?>) {
      result.ignore();
    }
  }

  /// Blocked clients get another look once each command has finished.
  void wakeBlocked() => blocking.wake();

  void disconnected(Client client) {
    _pubSub.unsubscribeAll(client);
    replication.forget(client);
    blocking.cancel(client);
    blocking.wake();
  }

  Uint8List _watch(Client client, List<String> args) {
    if (client.inTransaction) {
      return Resp.error('ERR WATCH inside MULTI is not allowed');
    }
    if (args.length < 2) {
      return Resp.error("ERR wrong number of arguments for 'watch' command");
    }
    for (final key in args.sublist(1)) {
      client.watchedVersions[key] = db.version(key);
    }
    return Resp.ok;
  }

  Uint8List _exec(Client client) {
    final queued = client.queuedCommands;
    if (queued == null) {
      return Resp.error('ERR EXEC without MULTI');
    }
    client.queuedCommands = null;
    if (client.transactionRejected) {
      client.watchedVersions.clear();
      return Resp.error('EXECABORT Transaction discarded because of previous errors.');
    }

    // Any change to a watched key since WATCH, even setting it back to the
    // same value, means the transaction was built on stale data.
    final stale = client.watchedVersions.entries.any((watched) => db.version(watched.key) != watched.value);
    client.watchedVersions.clear();
    if (stale) {
      return Resp.nullArray;
    }

    final replies = <Uint8List>[];
    final couldBlock = client.mustNotBlock;
    client.mustNotBlock = true; // a transaction runs all at once, so nothing in it may wait
    try {
      for (final command in queued) {
        final reply = _execute(client, command);
        if (reply is Future<Uint8List?>) {
          reply.ignore();
          replies.add(Resp.nullBulk);
        } else {
          replies.add(reply ?? Resp.nullBulk);
        }
      }
    } finally {
      client.mustNotBlock = couldBlock;
    }
    return Resp.array(replies);
  }

  FutureOr<Uint8List?> _execute(Client client, List<String> args) {
    final name = args[0].toUpperCase();
    final handler = _handlers[name];
    if (handler == null) {
      return Resp.error("ERR unknown command '${args[0]}'");
    }

    FutureOr<Uint8List?> result;
    try {
      result = handler(client, args);
    } on CommandError catch (e) {
      return Resp.error(e.message);
    } on IndexError {
      return _wrongArity(name);
    } on RangeError {
      return _wrongArity(name);
    } on FormatException {
      return Resp.error('ERR value is not an integer or out of range');
    }

    if (result is Future<Uint8List?>) {
      return result; // only blocking reads end up here, and they're never writes
    }
    if (_writes.contains(name) && !Resp.isError(result)) {
      _recordWrite(args);
    }
    return result;
  }

  static Uint8List _wrongArity(String name) =>
      Resp.error("ERR wrong number of arguments for '${name.toLowerCase()}' command");

  /// Hands a write to the AOF and to any replicas.
  void _recordWrite(List<String> command) {
    if (_replaying) {
      return;
    }
    _aof?.append(command);
    replication.propagate(command);
  }
}
