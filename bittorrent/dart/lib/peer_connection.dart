import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'bencode.dart';
import 'errors.dart';
import 'sha1.dart';
import 'torrent.dart';
import 'tracker.dart';

/// Our peer ID, picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
final String ourPeerIdText = _randomPeerId();
final Uint8List _ourPeerId = ascii.encode(ourPeerIdText);

String _randomPeerId() {
  const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final random = Random.secure();
  final id = StringBuffer('-DT0001-'); // a client tag, as the common peer ID convention suggests
  while (id.length < 20) {
    id.write(alphabet[random.nextInt(alphabet.length)]);
  }
  return id.toString();
}

typedef Message = ({int id, Uint8List payload});

/// One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10).
class PeerConnection {
  static final Uint8List _protocol = ascii.encode('BitTorrent protocol');
  static const _blockSize = 16 * 1024;
  static const _maxPendingRequests = 5;
  static const _connectTimeout = Duration(seconds: 10);
  static const _readTimeout = Duration(seconds: 30); // a peer that goes quiet this long isn't coming back
  static const _maxMessageLength = 1 << 24;

  // The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
  static const _ourMetadataExtensionId = 16;

  // Message IDs from the spec.
  static const _choke = 0;
  static const _unchoke = 1;
  static const _interested = 2;
  static const _bitfield = 5;
  static const _request = 6;
  static const _piece = 7;
  static const _extended = 20;

  final Socket _socket;
  final _SocketReader _in;
  bool _closed = false;

  late Uint8List _remotePeerId;
  bool _remoteSupportsExtensions = false;
  int? _remoteMetadataExtensionId;
  bool _sawBitfield = false;
  bool _choked = true;
  bool _sentInterested = false;

  PeerConnection._(this._socket) : _in = _SocketReader(_socket, _readTimeout) {
    // Write errors land here. We'll notice the broken connection on the next read anyway.
    _socket.done.ignore();
  }

  /// With [withExtensions] on, the handshake also advertises BEP 10.
  static Future<PeerConnection> open(
      PeerAddress peer, Uint8List infoHash, bool withExtensions) async {
    final socket =
        await Socket.connect(peer.host, peer.port, timeout: _connectTimeout);
    final connection = PeerConnection._(socket);
    try {
      await connection._handshake(infoHash, withExtensions);
      return connection;
    } catch (_) {
      connection.close();
      rethrow;
    }
  }

  Future<void> _handshake(Uint8List infoHash, bool withExtensions) async {
    final reserved = Uint8List(8);
    if (withExtensions) {
      reserved[5] = 0x10; // bit 20 from the right says "I support the extension protocol"
    }
    final message = BytesBuilder(copy: false)
      ..addByte(_protocol.length)
      ..add(_protocol)
      ..add(reserved)
      ..add(infoHash)
      ..add(_ourPeerId);
    _write(message.takeBytes());

    final protocolLength = (await _in.read(1))[0];
    final protocol = await _in.read(protocolLength);
    final theirReserved = await _in.read(8);
    final theirInfoHash = await _in.read(20);
    _remotePeerId = await _in.read(20);
    if (!bytesEqual(protocol, _protocol)) {
      throw const BitTorrentException("peer didn't answer with a BitTorrent handshake");
    }
    if (!bytesEqual(theirInfoHash, infoHash)) {
      throw const BitTorrentException('peer is serving a different torrent');
    }
    _remoteSupportsExtensions = (theirReserved[5] & 0x10) != 0;
  }

  Uint8List get remotePeerId => _remotePeerId;

  /// The peer's ID for ut_metadata, or null if it doesn't support it.
  int? get remoteMetadataExtensionId => _remoteMetadataExtensionId;

  /// Waits for the peer's bitfield, then trades extension handshakes if the
  /// peer supports them. Afterwards we know which ID it wants for ut_metadata.
  Future<void> exchangeExtensionHandshakes() async {
    while (!_sawBitfield) {
      await _nextMessage();
    }
    if (!_remoteSupportsExtensions) {
      return;
    }
    final handshake = Bencode.encode({
      'm': {'ut_metadata': _ourMetadataExtensionId}
    });
    _send(_extended, [0, ...handshake]);
    while (_remoteMetadataExtensionId == null) {
      await _nextMessage();
    }
  }

  /// Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash.
  Future<Map<String, Object>> fetchMetadata(Uint8List infoHash) async {
    final extensionId = _remoteMetadataExtensionId;
    if (extensionId == null) {
      throw const BitTorrentException("peer doesn't support the metadata extension");
    }
    final request = Bencode.encode({'msg_type': 0, 'piece': 0});
    _send(_extended, [extensionId & 0xFF, ...request]);

    while (true) {
      final message = await _nextMessage();
      if (message.id != _extended ||
          message.payload.isEmpty ||
          message.payload[0] != _ourMetadataExtensionId) {
        continue;
      }
      // The payload is a bencoded header, and the metadata itself follows straight after it.
      final body = Uint8List.sublistView(message.payload, 1);
      final (headerValue, headerEnd) = Bencode.decodePrefix(body);
      final header = dictionary(headerValue);
      if (header['msg_type'] != 1) {
        throw const BitTorrentException('peer rejected our metadata request');
      }
      final metadata = Uint8List.sublistView(body, headerEnd);
      if (!bytesEqual(sha1(metadata), infoHash)) {
        throw const BitTorrentException("metadata from peer doesn't match the info hash");
      }
      return dictionary(Bencode.decode(metadata));
    }
  }

  /// Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash.
  Future<Uint8List> downloadPiece(int index, int size, Uint8List expectedHash) async {
    if (!_sentInterested) {
      _send(_interested, const []);
      _sentInterested = true;
    }
    while (_choked) {
      await _nextMessage();
    }

    final piece = Uint8List(size);
    final blockCount = (size + _blockSize - 1) ~/ _blockSize;
    var requested = 0;
    var received = 0;
    while (received < blockCount) {
      // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
      while (requested < blockCount && requested - received < _maxPendingRequests) {
        final begin = requested * _blockSize;
        final request = ByteData(12)
          ..setUint32(0, index)
          ..setUint32(4, begin)
          ..setUint32(8, min(_blockSize, size - begin));
        _send(_request, request.buffer.asUint8List());
        requested++;
      }

      final message = await _nextMessage();
      if (message.id == _choke) {
        throw const BitTorrentException('peer choked us mid-piece');
      }
      if (message.id != _piece) {
        continue;
      }
      if (message.payload.length < 8) {
        throw const BitTorrentException('peer sent a truncated piece message');
      }
      final header = ByteData.sublistView(message.payload, 0, 8);
      final pieceIndex = header.getUint32(0);
      final begin = header.getUint32(4);
      if (pieceIndex == index) {
        final block = Uint8List.sublistView(message.payload, 8);
        if (begin + block.length > size) {
          throw BitTorrentException('peer sent a block outside piece $index');
        }
        piece.setRange(begin, begin + block.length, block);
        received++;
      }
    }

    if (!bytesEqual(sha1(piece), expectedHash)) {
      throw BitTorrentException('piece $index failed its hash check');
    }
    return piece;
  }

  /// Reads the next message, skipping keep-alives, and keeps track of the
  /// state messages (choke, unchoke, bitfield, extension handshake) along the way.
  Future<Message> _nextMessage() async {
    while (true) {
      final length = ByteData.sublistView(await _in.read(4)).getUint32(0);
      if (length == 0) {
        continue; // keep-alive
      }
      if (length > _maxMessageLength) {
        throw BitTorrentException('peer sent an oversized message ($length bytes)');
      }
      final id = (await _in.read(1))[0];
      // The reader waits until it has the whole payload, however TCP splits it up.
      final payload = await _in.read(length - 1);

      switch (id) {
        case _choke:
          _choked = true;
        case _unchoke:
          _choked = false;
        case _bitfield:
          _sawBitfield = true;
        case _extended:
          if (payload.isNotEmpty && payload[0] == 0) {
            _rememberExtensionIds(payload);
          }
      }
      return (id: id, payload: payload);
    }
  }

  void _rememberExtensionIds(Uint8List payload) {
    final handshake = dictionary(Bencode.decode(Uint8List.sublistView(payload, 1)));
    final extensions = dictionary(handshake['m'] ?? <String, Object>{});
    final id = extensions['ut_metadata'];
    if (id is int) {
      _remoteMetadataExtensionId = id;
    }
  }

  void _send(int id, List<int> payload) {
    final message = Uint8List(5 + payload.length);
    ByteData.sublistView(message).setUint32(0, payload.length + 1);
    message[4] = id;
    message.setRange(5, message.length, payload);
    _write(message);
  }

  void _write(Uint8List data) {
    if (_closed) {
      throw const BitTorrentException('connection is closed');
    }
    _socket.add(data);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _in.cancel();
    _socket.destroy();
  }
}

/// Turns the socket's stream of chunks into "give me exactly n bytes", with a timeout.
class _SocketReader {
  final Duration _timeout;
  final _chunks = ListQueue<Uint8List>();
  int _available = 0;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;
  late final StreamSubscription<Uint8List> _subscription;

  _SocketReader(Stream<Uint8List> stream, this._timeout) {
    _subscription = stream.listen(
      (chunk) {
        _chunks.add(chunk);
        _available += chunk.length;
        _wake();
      },
      onError: (Object error) {
        _error = error;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
      cancelOnError: true,
    );
  }

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    waiter?.complete();
  }

  Future<Uint8List> read(int count) async {
    while (_available < count) {
      final error = _error;
      if (error != null) {
        throw BitTorrentException('connection failed: ${errorMessage(error)}');
      }
      if (_done) {
        throw const BitTorrentException('peer closed the connection');
      }
      final waiter = _waiter = Completer<void>();
      await waiter.future.timeout(_timeout,
          onTimeout: () => throw const BitTorrentException('read timed out'));
    }

    final result = Uint8List(count);
    var filled = 0;
    while (filled < count) {
      final chunk = _chunks.removeFirst();
      final take = min(count - filled, chunk.length);
      result.setRange(filled, filled + take, chunk);
      filled += take;
      if (take < chunk.length) {
        _chunks.addFirst(Uint8List.sublistView(chunk, take));
      }
    }
    _available -= count;
    return result;
  }

  void cancel() {
    _subscription.cancel();
    _wake();
  }
}
