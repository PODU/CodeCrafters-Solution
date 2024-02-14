"use strict";
// Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
// by interleaving the bits of the latitude and longitude, so places that are
// close together tend to get scores that are close together.

const resp = require("../resp");
const { SortedSet } = require("../sortedset");
const { formatNumber, formatFixed } = require("../numbers");
const { CommandError, WrongArgs, arg, parseDouble } = require("../errors");

const MIN_LATITUDE = -85.05112878;
const MAX_LATITUDE = 85.05112878;
const MIN_LONGITUDE = -180;
const MAX_LONGITUDE = 180;
const LATITUDE_RANGE = MAX_LATITUDE - MIN_LATITUDE;
const LONGITUDE_RANGE = MAX_LONGITUDE - MIN_LONGITUDE;
const CELLS = 2 ** 26; // 26 bits for each coordinate

// The exact radius Redis uses, so our distances agree with theirs to the millimetre.
const EARTH_RADIUS_METRES = 6372797.560856;
const DEGREES_TO_RADIANS = 0.017453292519943295;

/** Java's (long) cast: NaN becomes 0, and the rest truncates toward zero. */
function toLong(value) {
  if (Number.isNaN(value)) {
    return 0;
  }
  return Math.trunc(Math.max(-(2 ** 63), Math.min(2 ** 63, value)));
}

function cell(offset, range) {
  return Math.min(toLong((CELLS * offset) / range), CELLS - 1);
}

/** Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate. */
function spreadBits(v) {
  v &= 0xffffffffn;
  v = (v | (v << 16n)) & 0x0000ffff0000ffffn;
  v = (v | (v << 8n)) & 0x00ff00ff00ff00ffn;
  v = (v | (v << 4n)) & 0x0f0f0f0f0f0f0f0fn;
  v = (v | (v << 2n)) & 0x3333333333333333n;
  v = (v | (v << 1n)) & 0x5555555555555555n;
  return v;
}

/** The reverse of spreadBits: picks out the even bits and packs them together. */
function gatherBits(v) {
  v &= 0x5555555555555555n;
  v = (v | (v >> 1n)) & 0x3333333333333333n;
  v = (v | (v >> 2n)) & 0x0f0f0f0f0f0f0f0fn;
  v = (v | (v >> 4n)) & 0x00ff00ff00ff00ffn;
  v = (v | (v >> 8n)) & 0x0000ffff0000ffffn;
  v = (v | (v >> 16n)) & 0x00000000ffffffffn;
  return v;
}

function encode(longitude, latitude) {
  const latitudeCell = BigInt(cell(latitude - MIN_LATITUDE, LATITUDE_RANGE));
  const longitudeCell = BigInt(cell(longitude - MIN_LONGITUDE, LONGITUDE_RANGE));
  return Number(spreadBits(latitudeCell) | (spreadBits(longitudeCell) << 1n));
}

/** Gives back [longitude, latitude]: the middle of the cell the score points to. */
function decode(score) {
  const bits = BigInt.asUintN(64, BigInt(toLong(score)));
  const latitudeCell = Number(gatherBits(bits));
  const longitudeCell = Number(gatherBits(bits >> 1n));
  const latitude = MIN_LATITUDE + (LATITUDE_RANGE * (latitudeCell + 0.5)) / CELLS;
  const longitude = MIN_LONGITUDE + (LONGITUDE_RANGE * (longitudeCell + 0.5)) / CELLS;
  return [longitude, latitude];
}

/** Great-circle distance between two [longitude, latitude] points, in metres. */
function haversine(from, to) {
  const fromLatitude = from[1] * DEGREES_TO_RADIANS;
  const toLatitude = to[1] * DEGREES_TO_RADIANS;
  const u = Math.sin((toLatitude - fromLatitude) / 2);
  const v = Math.sin(((to[0] - from[0]) * DEGREES_TO_RADIANS) / 2);
  return 2 * EARTH_RADIUS_METRES * Math.asin(Math.sqrt(u * u + Math.cos(fromLatitude) * Math.cos(toLatitude) * v * v));
}

function metresPer(unit) {
  switch (unit.toLowerCase()) {
    case "m":
      return 1;
    case "km":
      return 1000;
    case "mi":
      return 1609.34;
    case "ft":
      return 0.3048;
    default:
      throw new CommandError("ERR unsupported unit provided. please use M, KM, FT, MI");
  }
}

function parseCoordinate(text) {
  const value = parseDouble(text);
  if (value === null) {
    throw new CommandError("ERR value is not a valid float");
  }
  return value;
}

function register(handlers, { db }) {
  const zset = (key) => db.getTyped(key, "zset");

  handlers.set("GEOADD", (client, args) => {
    const key = arg(args, 1);
    const triples = args.slice(2);
    if (triples.length === 0 || triples.length % 3 !== 0) {
      throw new WrongArgs();
    }
    const scores = [];
    for (let i = 0; i < triples.length; i += 3) {
      const longitude = parseCoordinate(triples[i]);
      const latitude = parseCoordinate(triples[i + 1]);
      if (
        longitude < MIN_LONGITUDE ||
        longitude > MAX_LONGITUDE ||
        latitude < MIN_LATITUDE ||
        latitude > MAX_LATITUDE
      ) {
        throw new CommandError(
          `ERR invalid longitude,latitude pair ${formatFixed(longitude, 6)},${formatFixed(latitude, 6)}`
        );
      }
      scores.push(encode(longitude, latitude));
    }
    let set = zset(key);
    if (set === null) {
      set = new SortedSet();
      db.put(key, set);
    }
    let added = 0;
    scores.forEach((score, i) => {
      if (set.add(triples[i * 3 + 2], score)) {
        added++;
      }
    });
    db.touch(key);
    return resp.integer(added);
  });

  handlers.set("GEOPOS", (client, args) => {
    const set = zset(arg(args, 1));
    const positions = args.slice(2).map((member) => {
      const score = set === null ? null : set.score(member);
      if (score === null) {
        return resp.NULL_ARRAY;
      }
      const [longitude, latitude] = decode(score);
      return resp.bulkArray([formatNumber(longitude), formatNumber(latitude)]);
    });
    return resp.array(positions);
  });

  handlers.set("GEODIST", (client, args) => {
    const set = zset(arg(args, 1));
    const unit = args.length > 4 ? metresPer(args[4]) : 1;
    const first = set === null ? null : set.score(arg(args, 2));
    const second = set === null ? null : set.score(arg(args, 3));
    if (first === null || second === null) {
      return resp.NULL_BULK;
    }
    const metres = haversine(decode(first), decode(second));
    return resp.bulk(formatFixed(metres / unit, 4));
  });

  // Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
  handlers.set("GEOSEARCH", (client, args) => {
    let centre = null;
    let radiusMetres = null;
    for (let i = 2; i < args.length; i++) {
      const option = args[i].toUpperCase();
      if (option === "FROMLONLAT") {
        centre = [parseCoordinate(arg(args, i + 1)), parseCoordinate(arg(args, i + 2))];
        i += 2;
      } else if (option === "BYRADIUS") {
        radiusMetres = parseCoordinate(arg(args, i + 1)) * metresPer(arg(args, i + 2));
        i += 2;
      }
      // ASC, DESC and friends don't change which members match
    }
    if (centre === null || radiusMetres === null) {
      throw new CommandError("ERR syntax error");
    }
    const set = zset(arg(args, 1));
    const found = [];
    if (set !== null) {
      for (const [member, score] of set.scores) {
        if (haversine(centre, decode(score)) <= radiusMetres) {
          found.push(member);
        }
      }
    }
    return resp.bulkArray(found);
  });
}

module.exports = { register };
