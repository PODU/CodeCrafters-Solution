import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'bencode.dart';
import 'sha1.dart';

/// What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link.
class Torrent {
  final String trackerUrl;
  final Uint8List infoHash;
  final int length;
  final int pieceLength;
  final List<Uint8List> pieceHashes;

  Torrent(this.trackerUrl, this.infoHash, this.length, this.pieceLength,
      this.pieceHashes);

  static Torrent fromFile(String path) {
    final metainfo = dictionary(Bencode.decode(File(path).readAsBytesSync()));
    final announce = utf8.decode(bytes(metainfo['announce']), allowMalformed: true);
    final info = dictionary(metainfo['info']);
    // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    return fromInfo(announce, info, sha1(Bencode.encode(info)));
  }

  /// For magnet links, where the info dictionary arrives from a peer instead of a file.
  static Torrent fromInfo(
      String trackerUrl, Map<String, Object> info, Uint8List infoHash) {
    final pieces = bytes(info['pieces']);
    final hashes = <Uint8List>[];
    for (var i = 0; i < pieces.length; i += 20) {
      hashes.add(Uint8List.fromList(pieces.sublist(i, i + 20)));
    }
    return Torrent(trackerUrl, infoHash, integer(info['length']),
        integer(info['piece length']), hashes);
  }

  /// Every piece is pieceLength long except the last, which gets whatever is left over.
  int sizeOfPiece(int index) => min(pieceLength, length - index * pieceLength);

  String describe() {
    final text = StringBuffer()
      ..write('Tracker URL: ')
      ..write(trackerUrl)
      ..write('\n')
      ..write('Length: ')
      ..write(length)
      ..write('\n')
      ..write('Info Hash: ')
      ..write(hex(infoHash))
      ..write('\n')
      ..write('Piece Length: ')
      ..write(pieceLength)
      ..write('\n')
      ..write('Piece Hashes:');
    for (final hash in pieceHashes) {
      text
        ..write('\n')
        ..write(hex(hash));
    }
    return text.toString();
  }
}

Map<String, Object> dictionary(Object? value) {
  if (value is Map<String, Object>) return value;
  throw FormatException('expected a bencoded dictionary, got ${_kind(value)}');
}

Uint8List bytes(Object? value) {
  if (value is Uint8List) return value;
  throw FormatException('expected a bencoded string, got ${_kind(value)}');
}

int integer(Object? value) {
  if (value is int) return value;
  throw FormatException('expected a bencoded integer, got ${_kind(value)}');
}

String _kind(Object? value) => value == null ? 'nothing' : '${value.runtimeType}';

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

final _hexDigits = RegExp(r'^[0-9a-fA-F]*$');

Uint8List parseHex(String text) {
  if (text.length.isOdd || !_hexDigits.hasMatch(text)) {
    throw FormatException('not a hex string: $text');
  }
  final result = Uint8List(text.length ~/ 2);
  for (var i = 0; i < result.length; i++) {
    result[i] = int.parse(text.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return result;
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
