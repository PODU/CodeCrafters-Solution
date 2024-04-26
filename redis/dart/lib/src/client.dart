import 'dart:io';
import 'dart:typed_data';

class Client {
  /// [socket] can be null for internal work like replaying the AOF, where nobody's listening.
  Client(this._socket, {required this.authenticated});

  final Socket? _socket;

  bool authenticated;
  String username = 'default';

  /// Commands waiting for EXEC. Null when we're not inside MULTI.
  List<List<String>>? queuedCommands;

  /// Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
  bool transactionRejected = false;

  /// Key to the version it had when WATCH was called.
  final Map<String, int> watchedVersions = {};

  /// Insertion ordered, like Java's LinkedHashSet.
  final Set<String> channels = <String>{};

  /// For a replica connected to us: how far into our stream it says it has got.
  int acknowledgedOffset = 0;

  /// Blocking commands answer straight away instead of waiting: set inside
  /// EXEC, while replaying the AOF, and for the link to our master.
  bool mustNotBlock = false;

  bool closed = false;

  bool get inTransaction => queuedCommands != null;

  bool get isSubscribed => channels.isNotEmpty;

  void send(Uint8List bytes) {
    final socket = _socket;
    if (socket == null || closed) {
      return;
    }
    try {
      socket.add(bytes);
    } catch (_) {
      // The reading side will notice the broken connection and clean up.
    }
  }
}
