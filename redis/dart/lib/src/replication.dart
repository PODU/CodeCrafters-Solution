import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'blocking.dart';
import 'client.dart';
import 'config.dart';
import 'handler.dart';
import 'numbers.dart';
import 'resp.dart';

/// The master's side of replication: handshakes, forwarding writes, and WAIT.
class Replication {
  Replication(Config config, this._blocking) : _isReplica = config.replicaOf != null;

  static const replicationId = '8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb';

  // A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
  static final Uint8List emptySnapshot = base64Decode(
      'UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==');

  static final Uint8List _getAck = Resp.bulkArray(['REPLCONF', 'GETACK', '*']);

  final Blocking _blocking;
  final bool _isReplica;
  final List<Client> _replicas = [];

  /// How many bytes we've streamed to replicas since starting up.
  int _offset = 0;

  void register(Map<String, Handler> handlers) {
    handlers['REPLCONF'] = _replconf;
    handlers['PSYNC'] = _psync;
    handlers['WAIT'] = _waitForReplicas;
  }

  String info() => '# Replication\r\n'
      'role:${_isReplica ? 'slave' : 'master'}\r\n'
      'connected_slaves:${_replicas.length}\r\n'
      'master_replid:$replicationId\r\n'
      'master_repl_offset:$_offset\r\n';

  Uint8List? _replconf(Client client, List<String> args) {
    if (args[1].toUpperCase() == 'ACK') {
      // A replica answering our GETACK. WAIT might be waiting for exactly this,
      // and gets woken once this command has finished.
      client.acknowledgedOffset = parseLong(args[2]);
      return null;
    }
    return Resp.ok; // listening-port and capa are only informational
  }

  /// We always do a full resync: say so, then send the whole (empty) snapshot.
  Uint8List _psync(Client client, List<String> args) {
    _replicas.add(client);
    return Resp.concat([
      Resp.simple('FULLRESYNC $replicationId $_offset'),
      latin1Bytes('\$${emptySnapshot.length}\r\n'),
      emptySnapshot,
    ]);
  }

  void propagate(List<String> command) {
    if (_replicas.isEmpty) {
      return;
    }
    final encoded = Resp.bulkArray(command);
    for (final replica in _replicas) {
      replica.send(encoded);
    }
    _offset += encoded.length;
  }

  void forget(Client client) {
    _replicas.remove(client);
  }

  /// WAIT numreplicas timeout: how many replicas have everything we've sent so far?
  FutureOr<Uint8List?> _waitForReplicas(Client client, List<String> args) {
    final wanted = parseInt32(args[1]);
    final timeoutMillis = parseLong(args[2]);

    // Nothing's been written yet, so every replica is trivially up to date.
    if (_offset == 0 || _replicas.isEmpty) {
      return Resp.integer(_replicas.length);
    }

    final target = _offset;
    for (final replica in _replicas) {
      replica.send(_getAck);
    }
    _offset += _getAck.length;

    return _blocking.block(
      client,
      timeoutMillis: timeoutMillis == 0 ? null : timerMillis(timeoutMillis.toDouble()),
      check: () {
        final count = _caughtUp(target);
        return count >= wanted ? Resp.integer(count) : null;
      },
      onTimeout: () => Resp.integer(_caughtUp(target)),
    );
  }

  int _caughtUp(int target) => _replicas.where((replica) => replica.acknowledgedOffset >= target).length;

  static bool isGetAck(List<String> command) =>
      command.length >= 2 &&
      command[0].toUpperCase() == 'REPLCONF' &&
      command[1].toUpperCase() == 'GETACK';
}
