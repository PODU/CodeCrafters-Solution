import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:my_bittorrent/bencode.dart';
import 'package:my_bittorrent/downloader.dart';
import 'package:my_bittorrent/errors.dart';
import 'package:my_bittorrent/magnet.dart';
import 'package:my_bittorrent/peer_connection.dart';
import 'package:my_bittorrent/torrent.dart';
import 'package:my_bittorrent/tracker.dart';

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
const _unknownLength = 999;

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('Usage: ./your_program.sh <command> [args...]');
    await _exit(1);
  }

  var code = 0;
  try {
    switch (args[0]) {
      case 'decode':
        _println(_toGson(_toJson(Bencode.decode(utf8.encode(args[1])))));
      case 'info':
        _println(Torrent.fromFile(args[1]).describe());
      case 'peers':
        final torrent = Torrent.fromFile(args[1]);
        for (final peer in await Tracker.peers(
            torrent.trackerUrl, torrent.infoHash, torrent.length)) {
          _println('$peer');
        }
      case 'handshake':
        final torrent = Torrent.fromFile(args[1]);
        final connection =
            await PeerConnection.open(PeerAddress.parse(args[2]), torrent.infoHash, false);
        try {
          _println('Peer ID: ${hex(connection.remotePeerId)}');
        } finally {
          connection.close();
        }
      case 'download_piece':
        final torrent = Torrent.fromFile(args[3]);
        await (await _downloaderFor(torrent, false))
            .downloadPiece(int.parse(args[4]), args[2]);
      case 'download':
        final torrent = Torrent.fromFile(args[3]);
        await (await _downloaderFor(torrent, false)).downloadAll(args[2]);
      case 'magnet_parse':
        final magnet = Magnet.parse(args[1]);
        _println('Tracker URL: ${magnet.trackerUrl}');
        _println('Info Hash: ${hex(magnet.infoHash)}');
      case 'magnet_handshake':
        await _magnetHandshake(Magnet.parse(args[1]));
      case 'magnet_info':
        _println((await _magnetTorrent(Magnet.parse(args[1]))).describe());
      case 'magnet_download_piece':
        final torrent = await _magnetTorrent(Magnet.parse(args[3]));
        await (await _downloaderFor(torrent, true))
            .downloadPiece(int.parse(args[4]), args[2]);
      case 'magnet_download':
        final torrent = await _magnetTorrent(Magnet.parse(args[3]));
        await (await _downloaderFor(torrent, true)).downloadAll(args[2]);
      default:
        stderr.writeln('Unknown command: ${args[0]}');
        code = 1;
    }
  } catch (e) {
    stderr.writeln('Error: ${errorMessage(e)}');
    code = 1;
  }
  await _exit(code);
}

/// Flushes output, then exits even if a socket or timer is still hanging around.
Future<Never> _exit(int code) async {
  await stdout.flush();
  await stderr.flush();
  exit(code);
}

/// Writes UTF-8 whatever the platform's default encoding is.
void _println(String text) => stdout.add(utf8.encode('$text\n'));

Future<Downloader> _downloaderFor(Torrent torrent, bool withExtensions) async {
  final peers = await Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length);
  return Downloader(torrent, peers, withExtensions);
}

Future<void> _magnetHandshake(Magnet magnet) async {
  for (final peer
      in await Tracker.peers(magnet.trackerUrl, magnet.infoHash, _unknownLength)) {
    PeerConnection? connection;
    try {
      final opened = connection = await PeerConnection.open(peer, magnet.infoHash, true);
      await opened.exchangeExtensionHandshakes();
      _println('Peer ID: ${hex(opened.remotePeerId)}');
      final extensionId = opened.remoteMetadataExtensionId;
      if (extensionId != null) {
        _println('Peer Metadata Extension ID: $extensionId');
      }
      return;
    } on IOException catch (e) {
      stderr.writeln('Skipping peer $peer: ${errorMessage(e)}');
    } finally {
      connection?.close();
    }
  }
  throw const BitTorrentException("couldn't complete a handshake with any peer");
}

/// Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time.
Future<Torrent> _magnetTorrent(Magnet magnet) async {
  for (final peer
      in await Tracker.peers(magnet.trackerUrl, magnet.infoHash, _unknownLength)) {
    PeerConnection? connection;
    try {
      final opened = connection = await PeerConnection.open(peer, magnet.infoHash, true);
      await opened.exchangeExtensionHandshakes();
      final info = await opened.fetchMetadata(magnet.infoHash);
      return Torrent.fromInfo(magnet.trackerUrl ?? 'null', info, magnet.infoHash);
    } on IOException catch (e) {
      stderr.writeln('Skipping peer $peer: ${errorMessage(e)}');
    } finally {
      connection?.close();
    }
  }
  throw const BitTorrentException('no peer would give us the torrent\'s metadata');
}

/// Swaps bencode's raw types for ones that print nicely as JSON: byte strings become text.
Object? _toJson(Object value) {
  if (value is Uint8List) {
    return utf8.decode(value, allowMalformed: true);
  }
  if (value is List) {
    return [for (final item in value) _toJson(item as Object)];
  }
  if (value is Map) {
    // Keys were kept as Latin-1 to preserve their bytes. Read those bytes as UTF-8 for display.
    return <String, Object?>{
      for (final entry in value.entries)
        utf8.decode(latin1.encode(entry.key as String), allowMalformed: true):
            _toJson(entry.value as Object),
    };
  }
  return value;
}

/// JSON the way Gson (with HTML escaping off) writes it, so output matches the Java version byte for byte.
String _toGson(Object? value) {
  final out = StringBuffer();
  _writeGson(value, out);
  return out.toString();
}

void _writeGson(Object? value, StringBuffer out) {
  if (value == null) {
    out.write('null');
  } else if (value is String) {
    _writeGsonString(value, out);
  } else if (value is int) {
    out.write(value);
  } else if (value is List) {
    out.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) out.write(',');
      _writeGson(value[i], out);
    }
    out.write(']');
  } else if (value is Map) {
    out.write('{');
    var first = true;
    for (final entry in value.entries) {
      if (!first) out.write(',');
      first = false;
      _writeGsonString(entry.key as String, out);
      out.write(':');
      _writeGson(entry.value, out);
    }
    out.write('}');
  } else {
    _writeGsonString('$value', out);
  }
}

void _writeGsonString(String text, StringBuffer out) {
  out.write('"');
  for (final unit in text.codeUnits) {
    switch (unit) {
      case 0x22:
        out.write(r'\"');
      case 0x5C:
        out.write(r'\\');
      case 0x09:
        out.write(r'\t');
      case 0x08:
        out.write(r'\b');
      case 0x0A:
        out.write(r'\n');
      case 0x0D:
        out.write(r'\r');
      case 0x0C:
        out.write(r'\f');
      case 0x2028:
        out.write(r'\u2028');
      case 0x2029:
        out.write(r'\u2029');
      default:
        if (unit < 0x20) {
          out.write('\\u${unit.toRadixString(16).padLeft(4, '0')}');
        } else {
          out.writeCharCode(unit);
        }
    }
  }
  out.write('"');
}
