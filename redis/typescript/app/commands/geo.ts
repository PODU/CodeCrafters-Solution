import type { Args } from "../args.ts";
import type { Database } from "../database.ts";
import { ArityError, CommandError } from "../errors.ts";
import { formatFixed, formatNumber, parseDouble } from "../numbers.ts";
import * as resp from "../resp.ts";
import { SortedSet } from "../sortedSet.ts";
import type { Handlers } from "./types.ts";

/*
 * Locations live in an ordinary sorted set. Each score is a 52-bit geohash made by
 * interleaving the bits of the latitude and longitude, so places that are close
 * together tend to get scores that are close together.
 */

const MIN_LATITUDE = -85.05112878;
const MAX_LATITUDE = 85.05112878;
const MIN_LONGITUDE = -180;
const MAX_LONGITUDE = 180;
const LATITUDE_RANGE = MAX_LATITUDE - MIN_LATITUDE;
const LONGITUDE_RANGE = MAX_LONGITUDE - MIN_LONGITUDE;
const CELLS = 2 ** 26; // 26 bits for each coordinate

// The exact radius Redis uses, so our distances agree with theirs to the millimetre.
const EARTH_RADIUS_METRES = 6372797.560856;
const DEGREES_TO_RADIANS = Math.PI / 180;

type Point = { longitude: number; latitude: number };

export function registerGeo(handlers: Handlers, db: Database): void {
  handlers.set("GEOADD", (_client, args) => add(db, args));
  handlers.set("GEOPOS", (_client, args) => position(db, args));
  handlers.set("GEODIST", (_client, args) => distance(db, args));
  handlers.set("GEOSEARCH", (_client, args) => search(db, args));
}

function add(db: Database, args: Args): Buffer {
  const key = args.str(1);
  const triples = args.strsFrom(2);
  if (triples.length === 0 || triples.length % 3 !== 0) {
    throw new ArityError();
  }

  const scores: number[] = [];
  for (let i = 0; i < triples.length; i += 3) {
    const longitude = parseCoordinate(triples[i]!);
    const latitude = parseCoordinate(triples[i + 1]!);
    if (
      longitude < MIN_LONGITUDE || longitude > MAX_LONGITUDE
      || latitude < MIN_LATITUDE || latitude > MAX_LATITUDE
    ) {
      throw new CommandError(
        `ERR invalid longitude,latitude pair ${formatFixed(longitude, 6)},${formatFixed(latitude, 6)}`,
      );
    }
    scores.push(encode({ longitude, latitude }));
  }

  let set = db.getSortedSet(key);
  if (set === undefined) {
    set = new SortedSet();
    db.put(key, set);
  }
  let added = 0;
  scores.forEach((score, i) => {
    if (set.add(triples[i * 3 + 2]!, score)) {
      added++;
    }
  });
  db.touch(key);
  return resp.integer(added);
}

function position(db: Database, args: Args): Buffer {
  const set = db.getSortedSet(args.str(1));
  return resp.array(args.strsFrom(2).map((member) => {
    const score = set?.score(member);
    if (score === undefined) {
      return resp.NULL_ARRAY;
    }
    const point = decode(score);
    return resp.bulkArray([formatNumber(point.longitude), formatNumber(point.latitude)]);
  }));
}

function distance(db: Database, args: Args): Buffer {
  const set = db.getSortedSet(args.str(1));
  const unit = args.length > 4 ? metresPer(args.str(4)) : 1;
  const first = set === undefined ? undefined : set.score(args.str(2));
  const second = set === undefined ? undefined : set.score(args.str(3));
  if (first === undefined || second === undefined) {
    return resp.NULL_BULK;
  }
  const metres = haversine(decode(first), decode(second));
  return resp.bulk(formatFixed(metres / unit, 4));
}

/** Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for. */
function search(db: Database, args: Args): Buffer {
  let centre: Point | null = null;
  let radiusMetres: number | null = null;
  for (let i = 2; i < args.length; i++) {
    switch (args.str(i).toUpperCase()) {
      case "FROMLONLAT":
        centre = { longitude: parseCoordinate(args.str(i + 1)), latitude: parseCoordinate(args.str(i + 2)) };
        i += 2;
        break;
      case "BYRADIUS":
        radiusMetres = parseCoordinate(args.str(i + 1)) * metresPer(args.str(i + 2));
        i += 2;
        break;
      default:
        break; // ASC, DESC and friends don't change which members match
    }
  }
  if (centre === null || radiusMetres === null) {
    throw new CommandError("ERR syntax error");
  }

  const set = db.getSortedSet(args.str(1));
  const found: string[] = [];
  for (const [member, score] of set?.entries() ?? []) {
    if (haversine(centre, decode(score)) <= radiusMetres) {
      found.push(member);
    }
  }
  return resp.bulkArray(found);
}

export function encode(point: Point): number {
  const latitudeCell = cell(point.latitude - MIN_LATITUDE, LATITUDE_RANGE);
  const longitudeCell = cell(point.longitude - MIN_LONGITUDE, LONGITUDE_RANGE);
  return Number(spreadBits(BigInt(latitudeCell)) | (spreadBits(BigInt(longitudeCell)) << 1n));
}

/** The middle of the cell the score points to. */
export function decode(score: number): Point {
  const bits = BigInt(Math.trunc(score));
  const latitudeCell = Number(gatherBits(bits));
  const longitudeCell = Number(gatherBits(bits >> 1n));
  return {
    latitude: MIN_LATITUDE + LATITUDE_RANGE * (latitudeCell + 0.5) / CELLS,
    longitude: MIN_LONGITUDE + LONGITUDE_RANGE * (longitudeCell + 0.5) / CELLS,
  };
}

function cell(offset: number, range: number): number {
  return Math.min(Math.trunc(CELLS * offset / range) || 0, CELLS - 1); // NaN counts as 0, as in Java
}

/** Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate. */
function spreadBits(value: bigint): bigint {
  value &= 0xffffffffn;
  value = (value | (value << 16n)) & 0x0000ffff0000ffffn;
  value = (value | (value << 8n)) & 0x00ff00ff00ff00ffn;
  value = (value | (value << 4n)) & 0x0f0f0f0f0f0f0f0fn;
  value = (value | (value << 2n)) & 0x3333333333333333n;
  value = (value | (value << 1n)) & 0x5555555555555555n;
  return value;
}

/** The reverse of spreadBits: picks out the even bits and packs them together. */
function gatherBits(value: bigint): bigint {
  value &= 0x5555555555555555n;
  value = (value | (value >> 1n)) & 0x3333333333333333n;
  value = (value | (value >> 2n)) & 0x0f0f0f0f0f0f0f0fn;
  value = (value | (value >> 4n)) & 0x00ff00ff00ff00ffn;
  value = (value | (value >> 8n)) & 0x0000ffff0000ffffn;
  value = (value | (value >> 16n)) & 0x00000000ffffffffn;
  return value;
}

/** Great-circle distance between two points, in metres. */
function haversine(from: Point, to: Point): number {
  const fromLatitude = from.latitude * DEGREES_TO_RADIANS;
  const toLatitude = to.latitude * DEGREES_TO_RADIANS;
  const u = Math.sin((toLatitude - fromLatitude) / 2);
  const v = Math.sin((to.longitude - from.longitude) * DEGREES_TO_RADIANS / 2);
  return 2 * EARTH_RADIUS_METRES * Math.asin(Math.sqrt(u * u + Math.cos(fromLatitude) * Math.cos(toLatitude) * v * v));
}

function metresPer(unit: string): number {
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

function parseCoordinate(text: string): number {
  try {
    return parseDouble(text);
  } catch {
    throw new CommandError("ERR value is not a valid float");
  }
}
