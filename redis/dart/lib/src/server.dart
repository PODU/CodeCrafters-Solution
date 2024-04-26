import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'client.dart';
import 'commands.dart';
import 'config.dart';
import 'database.dart';
import 'replica_link.dart';
import 'resp_parser.dart';

/// Starts the server: restores saved data, listens, and links up with a master if we have one.
Future<void> runServer(List<String> arguments) async {
  final config = Config.fromArgs(arguments);
  final commands = Commands(Database(), config);
  commands.restorePersistedData();

  final ServerSocket listener;
  try {
    listener = await ServerSocket.bind(InternetAddress.anyIPv4, config.port, shared: false);
  } on SocketException catch (e) {
    stderr.writeln('Could not listen on port ${config.port}: $e');
    exit(1);
  }

  final replicaOf = config.replicaOf;
  if (replicaOf != null) {
    final master = replicaOf.trim().split(RegExp(r'\s+'));
    unawaited(ReplicaLink(master[0], int.parse(master[1]), config.port, commands).run());
  }

  listener.listen((socket) => _Connection(socket, commands).start());
}

/// One client connection. Bytes are buffered until whole commands are in,
/// and commands run strictly one after another: while a blocking command
/// waits, later commands from the same client wait behind it.
class _Connection {
  _Connection(Socket socket, Commands commands)
      : _socket = socket,
        _commands = commands,
        _client = Client(socket, authenticated: commands.acl.passwordlessLogin);

  final Socket _socket;
  final Commands _commands;
  final Client _client;
  final RespParser _parser = RespParser();
  bool _busy = false;

  void start() {
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    // A client vanishing mid-command is routine. Swallow the error it causes.
    _socket.done.then((_) {}, onError: (Object _) {});
    _socket.listen(
      _onData,
      onError: (Object _) => _close(graceful: false),
      onDone: () => _close(graceful: true),
      cancelOnError: true,
    );
  }

  void _onData(Uint8List chunk) {
    if (_client.closed) {
      return;
    }
    _parser.add(chunk);
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_busy) {
      return; // the loop below picks the new bytes up once the current command is done
    }
    _busy = true;
    try {
      while (!_client.closed) {
        final parsed = _parser.next();
        if (parsed == null) {
          break;
        }
        if (parsed.args.isEmpty) {
          continue;
        }
        final result = _commands.handle(_client, parsed.args);
        _commands.wakeBlocked();
        final Uint8List? reply;
        if (result is Future<Uint8List?>) {
          reply = await result;
        } else {
          reply = result;
        }
        if (reply != null) {
          _client.send(reply);
        }
      }
    } catch (e) {
      if (e is! ProtocolError) {
        stderr.writeln('Dropping a connection after an unexpected error: $e');
      }
      _close(graceful: false);
    } finally {
      _busy = false;
    }
  }

  void _close({required bool graceful}) {
    if (_client.closed) {
      return;
    }
    _client.closed = true;
    _commands.disconnected(_client);
    if (graceful) {
      // Let any replies still queued go out before the socket shuts.
      _socket.close().then((_) {}, onError: (Object _) {});
    } else {
      _socket.destroy();
    }
  }
}
