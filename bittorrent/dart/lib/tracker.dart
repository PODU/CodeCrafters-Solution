import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'bencode.dart';
import 'errors.dart';
import 'peer_connection.dart';
import 'torrent.dart';

class PeerAddress {
  final String host;
  final int port;

  const PeerAddress(this.host, this.port);

  /// Parses "host:port".
  static PeerAddress parse(String text) {
    final colon = text.lastIndexOf(':');
    return PeerAddress(text.substring(0, colon), int.parse(text.substring(colon + 1)));
  }

  @override
  String toString() => '$host:$port';
}

/// Asks an HTTP tracker which peers have the torrent.
class Tracker {
  Tracker._();

  static Future<List<PeerAddress>> peers(
      String? trackerUrl, Uint8List infoHash, int bytesLeft) async {
    if (trackerUrl == null) {
      throw const BitTorrentException('no tracker URL to ask for peers');
    }
    final query = 'info_hash=${_percentEncode(infoHash)}'
        '&peer_id=$ourPeerIdText'
        '&port=6881&uploaded=0&downloaded=0'
        '&left=$bytesLeft'
        '&compact=1';
    final uri = Uri.parse(trackerUrl + (trackerUrl.contains('?') ? '&' : '?') + query);

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    final Uint8List body;
    try {
      body = await _get(client, uri).timeout(const Duration(seconds: 20),
          onTimeout: () => throw const BitTorrentException('tracker timed out'));
    } finally {
      client.close(force: true);
    }

    final answer = dictionary(Bencode.decode(body));
    final reason = answer['failure reason'];
    if (reason is Uint8List) {
      throw BitTorrentException(
          'tracker refused: ${utf8.decode(reason, allowMalformed: true)}');
    }
    return _decodeCompactPeers(bytes(answer['peers']));
  }

  static Future<Uint8List> _get(HttpClient client, Uri uri) async {
    final request = await client.getUrl(uri); // follows redirects by default
    final response = await request.close();
    if (response.statusCode != 200) {
      throw BitTorrentException('tracker answered with HTTP ${response.statusCode}');
    }
    final body = BytesBuilder(copy: false);
    await for (final chunk in response) {
      body.add(chunk);
    }
    return body.takeBytes();
  }

  /// Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
  static List<PeerAddress> _decodeCompactPeers(Uint8List compact) {
    final peers = <PeerAddress>[];
    for (var i = 0; i + 6 <= compact.length; i += 6) {
      final address = '${compact[i]}.${compact[i + 1]}.${compact[i + 2]}.${compact[i + 3]}';
      final port = (compact[i + 4] << 8) | compact[i + 5];
      peers.add(PeerAddress(address, port));
    }
    return peers;
  }

  /// URL-encodes raw bytes. The info hash is binary, so Uri.encodeQueryComponent (which wants text) won't do.
  static String _percentEncode(Uint8List data) {
    final encoded = StringBuffer();
    for (final b in data) {
      final unreserved = (b >= 0x61 && b <= 0x7A) || // a-z
          (b >= 0x41 && b <= 0x5A) || // A-Z
          (b >= 0x30 && b <= 0x39) || // 0-9
          b == 0x2D || b == 0x5F || b == 0x2E || b == 0x7E; // - _ . ~
      if (unreserved) {
        encoded.writeCharCode(b);
      } else {
        encoded
          ..write('%')
          ..write(b.toRadixString(16).toUpperCase().padLeft(2, '0'));
      }
    }
    return encoded.toString();
  }
}
