import 'dart:typed_data';

import 'torrent.dart';

/// A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>
class Magnet {
  static const _hashPrefix = 'urn:btih:';

  final Uint8List infoHash;
  final String? name;
  final String? trackerUrl;

  Magnet(this.infoHash, this.name, this.trackerUrl);

  static Magnet parse(String link) {
    if (!link.startsWith('magnet:?')) {
      throw FormatException('not a magnet link: $link');
    }
    Uint8List? infoHash;
    String? name;
    String? tracker;
    for (final parameter in link.substring('magnet:?'.length).split('&')) {
      final equals = parameter.indexOf('=');
      if (equals < 0) {
        continue;
      }
      final key = parameter.substring(0, equals);
      // Like Java's URLDecoder: %XX escapes as UTF-8, and + means a space.
      final value = Uri.decodeQueryComponent(parameter.substring(equals + 1));
      switch (key) {
        case 'xt':
          if (value.startsWith(_hashPrefix)) {
            infoHash = parseHex(value.substring(_hashPrefix.length));
          }
        case 'dn':
          name = value;
        case 'tr':
          tracker ??= value; // we only use the first tracker
      }
    }
    if (infoHash == null) {
      throw const FormatException('magnet link has no xt=urn:btih: info hash');
    }
    return Magnet(infoHash, name, tracker);
  }
}
