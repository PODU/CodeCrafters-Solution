//! Sorted sets: ZADD, ZRANK, ZRANGE, ZCARD, ZSCORE and ZREM.

use crate::error::{arg, int_arg, parse_f64, rest, CmdError, CmdResult};
use crate::numfmt::format_number;
use crate::resp;
use crate::server::State;

use super::lists::resolve_range;

pub fn add(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let pairs = rest(args, 2)?;
    if pairs.is_empty() || pairs.len() % 2 != 0 {
        return Err(CmdError::WrongArgs);
    }

    // Parse every score first so a bad one leaves the set untouched.
    let mut scores = Vec::with_capacity(pairs.len() / 2);
    for i in 0..pairs.len() / 2 {
        scores.push(parse_score(&pairs[i * 2])?);
    }

    let set = st.db.zset_or_create(key)?;
    let mut added = 0;
    for (i, score) in scores.iter().enumerate() {
        if set.add(&pairs[i * 2 + 1], *score) {
            added += 1;
        }
    }
    st.db.touch(key);
    Ok(Some(resp::integer(added)))
}

pub fn rank(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let rank = match st.db.get_zset(key)? {
        None => None,
        Some(set) => set.rank(arg(args, 2)?),
    };
    Ok(Some(match rank {
        Some(r) => resp::integer(r as i64),
        None => resp::null_bulk(),
    }))
}

pub fn range(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let length = match st.db.get_zset(key)? {
        None => return Ok(Some(resp::empty_array())),
        Some(set) => set.len(),
    };
    let start = int_arg(args, 2)?;
    let stop = int_arg(args, 3)?;
    let names = match (resolve_range(start, stop, length), st.db.get_zset(key)?) {
        (Some((from, to)), Some(set)) => set.range(from, to),
        _ => return Ok(Some(resp::empty_array())),
    };
    Ok(Some(resp::bulk_array(&names)))
}

pub fn card(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let size = st.db.get_zset(key)?.map(|s| s.len()).unwrap_or(0);
    Ok(Some(resp::integer(size as i64)))
}

pub fn score(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let score = match st.db.get_zset(key)? {
        None => None,
        Some(set) => set.score(arg(args, 2)?),
    };
    Ok(Some(match score {
        Some(s) => resp::bulk(format_number(s).as_bytes()),
        None => resp::null_bulk(),
    }))
}

pub fn remove(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let (removed, now_empty) = match st.db.get_zset(key)? {
        None => return Ok(Some(resp::integer(0))),
        Some(set) => {
            let mut removed = 0i64;
            for member in rest(args, 2)? {
                if set.remove(member) {
                    removed += 1;
                }
            }
            (removed, set.len() == 0)
        }
    };
    if now_empty {
        st.db.remove(key);
    } else if removed > 0 {
        st.db.touch(key);
    }
    Ok(Some(resp::integer(removed)))
}

fn parse_score(text: &[u8]) -> Result<f64, CmdError> {
    let lower = text.to_ascii_lowercase();
    match lower.as_slice() {
        b"inf" | b"+inf" => return Ok(f64::INFINITY),
        b"-inf" => return Ok(f64::NEG_INFINITY),
        _ => {}
    }
    match parse_f64(text) {
        Some(score) if !score.is_nan() => Ok(score),
        _ => Err(CmdError::msg("ERR value is not a valid float")),
    }
}
