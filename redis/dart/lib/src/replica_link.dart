import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'client.dart';
import 'commands.dart';
import 'replication.dart';
import 'resp.dart';
import 'resp_parser.dart';

/// The replica's side: connect to the master, do the handshake, then apply whatever it sends.
class ReplicaLink {
  ReplicaLink(this._masterHost, this._masterPort, this._ourPort, this._commands);

  final String _masterHost;
  final int _masterPort;
  final int _ourPort;
  final Commands _commands;

  final RespParser _parser = RespParser();
  Completer<void>? _dataArrived;
  bool _closed = false;

  /// Set once the snapshot has been loaded and the master's writes start flowing.
  Client? _master;

  /// Bytes of commands processed from the master since the snapshot.
  int _processed = 0;

  Future<void> run() async {
    try {
      final socket = await Socket.connect(_masterHost, _masterPort);
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      socket.done.then((_) {}, onError: (Object _) {});
      socket.listen(_onData, onError: (Object _) => _onClosed(), onDone: _onClosed, cancelOnError: true);

      // Each step waits for the master's answer before moving on.
      socket.add(Resp.bulkArray(['PING']));
      await _readLine();
      socket.add(Resp.bulkArray(['REPLCONF', 'listening-port', '$_ourPort']));
      await _readLine();
      socket.add(Resp.bulkArray(['REPLCONF', 'capa', 'psync2']));
      await _readLine();
      socket.add(Resp.bulkArray(['PSYNC', '?', '-1']));
      await _readLine(); // +FULLRESYNC <id> <offset>
      _commands.loadSnapshot(await _readSnapshot());

      // The first writes can arrive in the same packet as the snapshot, so
      // whatever is already buffered gets processed straight away.
      _master = Client(socket, authenticated: true)..mustNotBlock = true;
      _followMaster();
    } catch (e) {
      stdout.writeln('Lost the connection to the master: $e');
    }
  }

  void _onData(Uint8List chunk) {
    _parser.add(chunk);
    if (_master != null) {
      _followMaster();
    } else {
      _signal();
    }
  }

  void _onClosed() {
    _closed = true;
    _master?.closed = true;
    _signal();
  }

  void _signal() {
    final waiting = _dataArrived;
    _dataArrived = null;
    waiting?.complete();
  }

  Future<void> _moreData() {
    if (_closed) {
      throw const SocketException('the master closed the connection');
    }
    return (_dataArrived ??= Completer<void>()).future;
  }

  Future<String> _readLine() async {
    while (true) {
      final line = _parser.readLine();
      if (line != null) {
        return line;
      }
      await _moreData();
    }
  }

  Future<Uint8List> _readSnapshot() async {
    while (true) {
      final snapshot = _parser.readSnapshot();
      if (snapshot != null) {
        return snapshot;
      }
      await _moreData();
    }
  }

  /// From here on the master streams its writes. We apply them without replying,
  /// except to GETACK, which asks how many bytes we've processed so far.
  void _followMaster() {
    final master = _master!;
    try {
      while (true) {
        final parsed = _parser.next();
        if (parsed == null) {
          return;
        }
        final command = parsed.args;
        if (Replication.isGetAck(command)) {
          // The answer leaves out this GETACK itself, which is still being processed.
          master.send(Resp.bulkArray(['REPLCONF', 'ACK', '$_processed']));
        } else if (command.isNotEmpty) {
          _commands.executeFromMaster(master, command);
          _commands.wakeBlocked();
        }
        _processed += parsed.length;
      }
    } on ProtocolError catch (e) {
      stdout.writeln('Bad data from the master: $e');
      _closed = true;
      master.closed = true;
    }
  }
}
