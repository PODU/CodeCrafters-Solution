"""Geospatial commands.

Locations live in an ordinary sorted set. Each score is a 52-bit geohash made by
interleaving the bits of the latitude and longitude, so places that are close
together tend to get scores that are close together.
"""

import math

from . import resp
from .errors import CommandError, WrongArgumentCount
from .parsing import format_fixed, format_number, parse_double, to_long
from .sorted_set import SortedSet

MIN_LATITUDE = -85.05112878
MAX_LATITUDE = 85.05112878
MIN_LONGITUDE = -180.0
MAX_LONGITUDE = 180.0
LATITUDE_RANGE = MAX_LATITUDE - MIN_LATITUDE
LONGITUDE_RANGE = MAX_LONGITUDE - MIN_LONGITUDE
CELLS = float(1 << 26)  # 26 bits for each coordinate

# The exact radius Redis uses, so our distances agree with theirs to the millimetre.
EARTH_RADIUS_METRES = 6372797.560856
DEGREES_TO_RADIANS = 0.017453292519943295  # what Java's Math.toRadians multiplies by


class GeoCommands:
    def __init__(self, db):
        self._db = db

    def register(self, handlers: dict) -> None:
        handlers["GEOADD"] = self._add
        handlers["GEOPOS"] = self._position
        handlers["GEODIST"] = self._distance
        handlers["GEOSEARCH"] = self._search

    def _add(self, client, args):
        key = args[1]
        triples = args[2:]
        if not triples or len(triples) % 3 != 0:
            raise WrongArgumentCount()

        scores = []
        for i in range(0, len(triples), 3):
            longitude = parse_coordinate(triples[i])
            latitude = parse_coordinate(triples[i + 1])
            if (longitude < MIN_LONGITUDE or longitude > MAX_LONGITUDE
                    or latitude < MIN_LATITUDE or latitude > MAX_LATITUDE):
                raise CommandError("ERR invalid longitude,latitude pair %s,%s"
                                   % (format_fixed(longitude, 6), format_fixed(latitude, 6)))
            scores.append(encode(longitude, latitude))

        zset = self._db.get(key, SortedSet)
        if zset is None:
            zset = SortedSet()
            self._db.put(key, zset)
        added = sum(1 for i, score in enumerate(scores) if zset.add(triples[i * 3 + 2], float(score)))
        self._db.touch(key)
        return resp.integer(added)

    def _position(self, client, args):
        zset = self._db.get(args[1], SortedSet)
        positions = []
        for member in args[2:]:
            score = None if zset is None else zset.score(member)
            if score is None:
                positions.append(resp.NULL_ARRAY)
            else:
                longitude, latitude = decode(to_long(score))
                positions.append(resp.bulk_array([format_number(longitude), format_number(latitude)]))
        return resp.array(positions)

    def _distance(self, client, args):
        zset = self._db.get(args[1], SortedSet)
        unit = metres_per(args[4]) if len(args) > 4 else 1.0
        first = None if zset is None else zset.score(args[2])
        second = None if zset is None else zset.score(args[3])
        if first is None or second is None:
            return resp.NULL_BULK
        metres = haversine(decode(to_long(first)), decode(to_long(second)))
        return resp.bulk(format_fixed(metres / unit, 4))

    def _search(self, client, args):
        """Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for."""
        centre = None
        radius_metres = None
        i = 2
        while i < len(args):
            option = args[i].upper()
            if option == "FROMLONLAT":
                centre = (parse_coordinate(args[i + 1]), parse_coordinate(args[i + 2]))
                i += 2
            elif option == "BYRADIUS":
                radius_metres = parse_coordinate(args[i + 1]) * metres_per(args[i + 2])
                i += 2
            # ASC, DESC and friends don't change which members match
            i += 1
        if centre is None or radius_metres is None:
            raise CommandError("ERR syntax error")

        zset = self._db.get(args[1], SortedSet)
        found = []
        if zset is not None:
            for member, score in zset.scores().items():
                if haversine(centre, decode(to_long(score))) <= radius_metres:
                    found.append(member)
        return resp.bulk_array(found)


def encode(longitude: float, latitude: float) -> int:
    latitude_cell = _cell(latitude - MIN_LATITUDE, LATITUDE_RANGE)
    longitude_cell = _cell(longitude - MIN_LONGITUDE, LONGITUDE_RANGE)
    return _spread_bits(latitude_cell) | (_spread_bits(longitude_cell) << 1)


def decode(score: int) -> tuple:
    """Gives back (longitude, latitude): the middle of the cell the score points to."""
    score &= (1 << 64) - 1
    latitude_cell = _gather_bits(score)
    longitude_cell = _gather_bits(score >> 1)
    latitude = MIN_LATITUDE + LATITUDE_RANGE * (latitude_cell + 0.5) / CELLS
    longitude = MIN_LONGITUDE + LONGITUDE_RANGE * (longitude_cell + 0.5) / CELLS
    return longitude, latitude


def _cell(offset: float, value_range: float) -> int:
    return min(to_long(CELLS * offset / value_range), int(CELLS) - 1)


def _spread_bits(value: int) -> int:
    """Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate."""
    value &= 0xFFFFFFFF
    value = (value | (value << 16)) & 0x0000FFFF0000FFFF
    value = (value | (value << 8)) & 0x00FF00FF00FF00FF
    value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0F
    value = (value | (value << 2)) & 0x3333333333333333
    value = (value | (value << 1)) & 0x5555555555555555
    return value


def _gather_bits(value: int) -> int:
    """The reverse of _spread_bits: picks out the even bits and packs them together."""
    value &= 0x5555555555555555
    value = (value | (value >> 1)) & 0x3333333333333333
    value = (value | (value >> 2)) & 0x0F0F0F0F0F0F0F0F
    value = (value | (value >> 4)) & 0x00FF00FF00FF00FF
    value = (value | (value >> 8)) & 0x0000FFFF0000FFFF
    value = (value | (value >> 16)) & 0x00000000FFFFFFFF
    return value


def haversine(origin: tuple, target: tuple) -> float:
    """Great-circle distance between two (longitude, latitude) points, in metres."""
    from_latitude = origin[1] * DEGREES_TO_RADIANS
    to_latitude = target[1] * DEGREES_TO_RADIANS
    u = math.sin((to_latitude - from_latitude) / 2)
    v = math.sin((target[0] - origin[0]) * DEGREES_TO_RADIANS / 2)
    return 2 * EARTH_RADIUS_METRES * math.asin(math.sqrt(u * u + math.cos(from_latitude) * math.cos(to_latitude) * v * v))


def metres_per(unit: str) -> float:
    units = {"m": 1.0, "km": 1000.0, "mi": 1609.34, "ft": 0.3048}
    try:
        return units[unit.lower()]
    except KeyError:
        raise CommandError("ERR unsupported unit provided. please use M, KM, FT, MI")


def parse_coordinate(text: str) -> float:
    try:
        return parse_double(text)
    except ValueError:
        raise CommandError("ERR value is not a valid float")
