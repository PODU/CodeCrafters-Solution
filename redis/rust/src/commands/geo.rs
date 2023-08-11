//! Geospatial commands. Locations live in an ordinary sorted set: each score is a
//! 52-bit geohash made by interleaving the bits of the latitude and longitude.

use crate::error::{arg, parse_f64, rest, upper, CmdError, CmdResult};
use crate::numfmt::{format_fixed, format_number};
use crate::resp;
use crate::server::State;

const MIN_LATITUDE: f64 = -85.05112878;
const MAX_LATITUDE: f64 = 85.05112878;
const MIN_LONGITUDE: f64 = -180.0;
const MAX_LONGITUDE: f64 = 180.0;
const LATITUDE_RANGE: f64 = MAX_LATITUDE - MIN_LATITUDE;
const LONGITUDE_RANGE: f64 = MAX_LONGITUDE - MIN_LONGITUDE;
const CELLS: f64 = (1u64 << 26) as f64; // 26 bits for each coordinate

// The exact radius Redis uses, so our distances agree with theirs to the millimetre.
const EARTH_RADIUS_METRES: f64 = 6372797.560856;

pub fn add(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let triples = rest(args, 2)?;
    if triples.is_empty() || triples.len() % 3 != 0 {
        return Err(CmdError::WrongArgs);
    }

    let mut scores = Vec::with_capacity(triples.len() / 3);
    for i in 0..triples.len() / 3 {
        let longitude = parse_coordinate(&triples[i * 3])?;
        let latitude = parse_coordinate(&triples[i * 3 + 1])?;
        if longitude < MIN_LONGITUDE
            || longitude > MAX_LONGITUDE
            || latitude < MIN_LATITUDE
            || latitude > MAX_LATITUDE
        {
            return Err(CmdError::msg(&format!(
                "ERR invalid longitude,latitude pair {},{}",
                format_fixed(longitude, 6),
                format_fixed(latitude, 6)
            )));
        }
        scores.push(encode(longitude, latitude));
    }

    let set = st.db.zset_or_create(key)?;
    let mut added = 0i64;
    for (i, score) in scores.iter().enumerate() {
        if set.add(&triples[i * 3 + 2], *score as f64) {
            added += 1;
        }
    }
    st.db.touch(key);
    Ok(Some(resp::integer(added)))
}

pub fn position(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let members = rest(args, 2)?;
    let set = st.db.get_zset(key)?;
    let mut positions = Vec::with_capacity(members.len());
    for member in members {
        let score = set.as_ref().and_then(|s| s.score(member));
        match score {
            None => positions.push(resp::null_array()),
            Some(score) => {
                let (longitude, latitude) = decode(score_bits(score));
                positions.push(resp::bulk_array(&[format_number(longitude), format_number(latitude)]));
            }
        }
    }
    Ok(Some(resp::array(positions)))
}

pub fn distance(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let unit = if args.len() > 4 { metres_per(&args[4])? } else { 1.0 };
    let (first, second) = match st.db.get_zset(key)? {
        None => (None, None),
        Some(set) => (set.score(arg(args, 2)?), set.score(arg(args, 3)?)),
    };
    let (first, second) = match (first, second) {
        (Some(a), Some(b)) => (a, b),
        _ => return Ok(Some(resp::null_bulk())),
    };
    let metres = haversine(decode(score_bits(first)), decode(score_bits(second)));
    Ok(Some(resp::bulk(format_fixed(metres / unit, 4).as_bytes())))
}

/// Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
pub fn search(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let mut centre: Option<(f64, f64)> = None;
    let mut radius_metres: Option<f64> = None;
    let mut i = 2;
    while i < args.len() {
        match upper(&args[i]).as_str() {
            "FROMLONLAT" => {
                let longitude = parse_coordinate(arg(args, i + 1)?)?;
                let latitude = parse_coordinate(arg(args, i + 2)?)?;
                centre = Some((longitude, latitude));
                i += 2;
            }
            "BYRADIUS" => {
                let radius = parse_coordinate(arg(args, i + 1)?)?;
                radius_metres = Some(radius * metres_per(arg(args, i + 2)?)?);
                i += 2;
            }
            _ => {} // ASC, DESC and friends don't change which members match
        }
        i += 1;
    }
    let (centre, radius_metres) = match (centre, radius_metres) {
        (Some(c), Some(r)) => (c, r),
        _ => return Err(CmdError::msg("ERR syntax error")),
    };

    let key = arg(args, 1)?;
    let mut found: Vec<Vec<u8>> = Vec::new();
    if let Some(set) = st.db.get_zset(key)? {
        for (name, score) in set.members() {
            if haversine(centre, decode(score_bits(score))) <= radius_metres {
                found.push(name);
            }
        }
    }
    Ok(Some(resp::bulk_array(&found)))
}

/// The geohash bits of a score, the way Java's `(long) score` gives them.
fn score_bits(score: f64) -> u64 {
    score as i64 as u64
}

fn encode(longitude: f64, latitude: f64) -> u64 {
    let latitude_cell = cell(latitude - MIN_LATITUDE, LATITUDE_RANGE);
    let longitude_cell = cell(longitude - MIN_LONGITUDE, LONGITUDE_RANGE);
    spread_bits(latitude_cell) | (spread_bits(longitude_cell) << 1)
}

/// Gives back (longitude, latitude): the middle of the cell the score points to.
fn decode(score: u64) -> (f64, f64) {
    let latitude_cell = gather_bits(score);
    let longitude_cell = gather_bits(score >> 1);
    let latitude = MIN_LATITUDE + LATITUDE_RANGE * (latitude_cell as f64 + 0.5) / CELLS;
    let longitude = MIN_LONGITUDE + LONGITUDE_RANGE * (longitude_cell as f64 + 0.5) / CELLS;
    (longitude, latitude)
}

fn cell(offset: f64, range: f64) -> u64 {
    let raw = (CELLS * offset / range) as i64;
    raw.min(CELLS as i64 - 1) as u64
}

/// Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
fn spread_bits(value: u64) -> u64 {
    let mut v = value & 0xFFFF_FFFF;
    v = (v | (v << 16)) & 0x0000_FFFF_0000_FFFF;
    v = (v | (v << 8)) & 0x00FF_00FF_00FF_00FF;
    v = (v | (v << 4)) & 0x0F0F_0F0F_0F0F_0F0F;
    v = (v | (v << 2)) & 0x3333_3333_3333_3333;
    v = (v | (v << 1)) & 0x5555_5555_5555_5555;
    v
}

/// The reverse of spread_bits: picks out the even bits and packs them together.
fn gather_bits(value: u64) -> u64 {
    let mut v = value & 0x5555_5555_5555_5555;
    v = (v | (v >> 1)) & 0x3333_3333_3333_3333;
    v = (v | (v >> 2)) & 0x0F0F_0F0F_0F0F_0F0F;
    v = (v | (v >> 4)) & 0x00FF_00FF_00FF_00FF;
    v = (v | (v >> 8)) & 0x0000_FFFF_0000_FFFF;
    v = (v | (v >> 16)) & 0x0000_0000_FFFF_FFFF;
    v
}

/// Great-circle distance between two (longitude, latitude) points, in metres.
fn haversine(from: (f64, f64), to: (f64, f64)) -> f64 {
    let from_latitude = from.1.to_radians();
    let to_latitude = to.1.to_radians();
    let u = ((to_latitude - from_latitude) / 2.0).sin();
    let v = ((to.0 - from.0).to_radians() / 2.0).sin();
    2.0 * EARTH_RADIUS_METRES * (u * u + from_latitude.cos() * to_latitude.cos() * v * v).sqrt().asin()
}

fn metres_per(unit: &[u8]) -> Result<f64, CmdError> {
    match unit.to_ascii_lowercase().as_slice() {
        b"m" => Ok(1.0),
        b"km" => Ok(1000.0),
        b"mi" => Ok(1609.34),
        b"ft" => Ok(0.3048),
        _ => Err(CmdError::msg("ERR unsupported unit provided. please use M, KM, FT, MI")),
    }
}

fn parse_coordinate(text: &[u8]) -> Result<f64, CmdError> {
    parse_f64(text).ok_or_else(|| CmdError::msg("ERR value is not a valid float"))
}
