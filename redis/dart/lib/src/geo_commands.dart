import 'dart:math' as math;
import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'database.dart';
import 'handler.dart';
import 'numbers.dart';
import 'resp.dart';
import 'sorted_set.dart';

/// Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
/// by interleaving the bits of the latitude and longitude, so places that are
/// close together tend to get scores that are close together.
class GeoCommands {
  GeoCommands(this._db);

  static const double _minLatitude = -85.05112878;
  static const double _maxLatitude = 85.05112878;
  static const double _minLongitude = -180;
  static const double _maxLongitude = 180;
  static const double _latitudeRange = _maxLatitude - _minLatitude;
  static const double _longitudeRange = _maxLongitude - _minLongitude;
  static const double _cells = 67108864.0; // 1 << 26: 26 bits for each coordinate

  // The exact radius Redis uses, so our distances agree with theirs to the millimetre.
  static const double _earthRadiusMetres = 6372797.560856;

  static const double _degreesToRadians = 0.017453292519943295; // what Java's toRadians uses

  final Database _db;

  void register(Map<String, Handler> handlers) {
    handlers['GEOADD'] = _add;
    handlers['GEOPOS'] = _position;
    handlers['GEODIST'] = _distance;
    handlers['GEOSEARCH'] = _search;
  }

  Uint8List _add(Client client, List<String> args) {
    final key = args[1];
    final triples = args.sublist(2);
    if (triples.isEmpty || triples.length % 3 != 0) {
      throw RangeError('GEOADD needs longitude latitude member triples');
    }

    final scores = <int>[];
    for (var i = 0; i < triples.length ~/ 3; i++) {
      final longitude = _parseCoordinate(triples[i * 3]);
      final latitude = _parseCoordinate(triples[i * 3 + 1]);
      if (longitude < _minLongitude ||
          longitude > _maxLongitude ||
          latitude < _minLatitude ||
          latitude > _maxLatitude) {
        throw CommandError('ERR invalid longitude,latitude pair '
            '${longitude.toStringAsFixed(6)},${latitude.toStringAsFixed(6)}');
      }
      scores.add(encode(longitude, latitude));
    }

    var set = _db.getAs<SortedSet>(key);
    if (set == null) {
      set = SortedSet();
      _db.put(key, set);
    }
    var added = 0;
    for (var i = 0; i < scores.length; i++) {
      if (set.add(triples[i * 3 + 2], scores[i].toDouble())) {
        added++;
      }
    }
    _db.touch(key);
    return Resp.integer(added);
  }

  Uint8List _position(Client client, List<String> args) {
    final set = _db.getAs<SortedSet>(args[1]);
    final positions = <Uint8List>[];
    for (final member in args.sublist(2)) {
      final score = set?.score(member);
      if (score == null) {
        positions.add(Resp.nullArray);
      } else {
        final (longitude, latitude) = decode(score.toInt());
        positions.add(Resp.bulkArray([formatNumber(longitude), formatNumber(latitude)]));
      }
    }
    return Resp.array(positions);
  }

  Uint8List _distance(Client client, List<String> args) {
    final set = _db.getAs<SortedSet>(args[1]);
    final unit = args.length > 4 ? _metresPer(args[4]) : 1.0;
    final first = set?.score(args[2]);
    final second = set?.score(args[3]);
    if (first == null || second == null) {
      return Resp.nullBulk;
    }
    final metres = _haversine(decode(first.toInt()), decode(second.toInt()));
    return Resp.bulk((metres / unit).toStringAsFixed(4));
  }

  /// Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
  Uint8List _search(Client client, List<String> args) {
    (double, double)? centre;
    double? radiusMetres;
    for (var i = 2; i < args.length; i++) {
      switch (args[i].toUpperCase()) {
        case 'FROMLONLAT':
          centre = (_parseCoordinate(args[i + 1]), _parseCoordinate(args[i + 2]));
          i += 2;
        case 'BYRADIUS':
          radiusMetres = _parseCoordinate(args[i + 1]) * _metresPer(args[i + 2]);
          i += 2;
        default:
          break; // ASC, DESC and friends don't change which members match
      }
    }
    if (centre == null || radiusMetres == null) {
      throw const CommandError('ERR syntax error');
    }

    final set = _db.getAs<SortedSet>(args[1]);
    final found = <String>[];
    if (set != null) {
      for (final member in set.scores.entries) {
        if (_haversine(centre, decode(member.value.toInt())) <= radiusMetres) {
          found.add(member.key);
        }
      }
    }
    return Resp.bulkArray(found);
  }

  static int encode(double longitude, double latitude) {
    final latitudeCell = _cell(latitude - _minLatitude, _latitudeRange);
    final longitudeCell = _cell(longitude - _minLongitude, _longitudeRange);
    return _spreadBits(latitudeCell) | (_spreadBits(longitudeCell) << 1);
  }

  /// Gives back (longitude, latitude): the middle of the cell the score points to.
  static (double, double) decode(int score) {
    final latitudeCell = _gatherBits(score);
    final longitudeCell = _gatherBits(score >>> 1);
    final latitude = _minLatitude + _latitudeRange * (latitudeCell + 0.5) / _cells;
    final longitude = _minLongitude + _longitudeRange * (longitudeCell + 0.5) / _cells;
    return (longitude, latitude);
  }

  static int _cell(double offset, double range) {
    final scaled = _cells * offset / range;
    final cell = scaled.isNaN ? 0 : scaled.toInt();
    return math.min(cell, _cells.toInt() - 1);
  }

  /// Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
  static int _spreadBits(int value) {
    value &= 0xFFFFFFFF;
    value = (value | (value << 16)) & 0x0000FFFF0000FFFF;
    value = (value | (value << 8)) & 0x00FF00FF00FF00FF;
    value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0F;
    value = (value | (value << 2)) & 0x3333333333333333;
    value = (value | (value << 1)) & 0x5555555555555555;
    return value;
  }

  /// The reverse of _spreadBits: picks out the even bits and packs them together.
  static int _gatherBits(int value) {
    value &= 0x5555555555555555;
    value = (value | (value >>> 1)) & 0x3333333333333333;
    value = (value | (value >>> 2)) & 0x0F0F0F0F0F0F0F0F;
    value = (value | (value >>> 4)) & 0x00FF00FF00FF00FF;
    value = (value | (value >>> 8)) & 0x0000FFFF0000FFFF;
    value = (value | (value >>> 16)) & 0x00000000FFFFFFFF;
    return value;
  }

  /// Great-circle distance between two (longitude, latitude) points, in metres.
  static double _haversine((double, double) from, (double, double) to) {
    final fromLatitude = from.$2 * _degreesToRadians;
    final toLatitude = to.$2 * _degreesToRadians;
    final u = math.sin((toLatitude - fromLatitude) / 2);
    final v = math.sin((to.$1 - from.$1) * _degreesToRadians / 2);
    return 2 *
        _earthRadiusMetres *
        math.asin(math.sqrt(u * u + math.cos(fromLatitude) * math.cos(toLatitude) * v * v));
  }

  static double _metresPer(String unit) {
    switch (unit.toLowerCase()) {
      case 'm':
        return 1;
      case 'km':
        return 1000;
      case 'mi':
        return 1609.34;
      case 'ft':
        return 0.3048;
      default:
        throw const CommandError('ERR unsupported unit provided. please use M, KM, FT, MI');
    }
  }

  static double _parseCoordinate(String text) {
    final value = parseDouble(text);
    if (value == null) {
      throw const CommandError('ERR value is not a valid float');
    }
    return value;
  }
}
