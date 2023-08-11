//! Streams: XADD, XRANGE and (blocking) XREAD.

use std::time::{Duration, Instant};

use crate::db::now_millis;
use crate::error::{arg, int_arg, parse_i64, rest, upper, CmdError, CmdResult};
use crate::resp;
use crate::server::{expired, Ctx, State};
use crate::stream::{Entry, Id};

pub fn add(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let fields: Vec<Vec<u8>> = rest(args, 3)?.to_vec();
    if fields.is_empty() || fields.len() % 2 != 0 {
        return Err(CmdError::WrongArgs);
    }

    let last = st.db.get_stream(key)?.map(|s| s.last_id).unwrap_or(Id::ZERO);
    // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    let id = next_id(arg(args, 2)?, last)?;
    let stream = st.db.stream_or_create(key)?;
    stream.entries.push(Entry { id, fields });
    stream.last_id = id;
    st.db.touch(key);
    Ok(Some(resp::bulk(id.to_string().as_bytes())))
}

/// Handles the three ways to give an ID: 5-3, 5-* and *.
fn next_id(requested: &[u8], last: Id) -> Result<Id, CmdError> {
    let id = if requested == b"*" {
        let millis = now_millis().max(last.millis);
        let sequence = if millis == last.millis { last.sequence.wrapping_add(1) } else { 0 };
        Id::new(millis, sequence)
    } else {
        let dash = requested.iter().position(|&b| b == b'-');
        let (time_part, sequence_part): (&[u8], &[u8]) = match dash {
            Some(d) => (&requested[..d], &requested[d + 1..]),
            None => (requested, &b"0"[..]),
        };
        let millis = parse_part(time_part)?;
        if sequence_part == b"*" {
            // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
            let next = if millis == last.millis {
                last.sequence.wrapping_add(1)
            } else if millis == 0 {
                1
            } else {
                0
            };
            Id::new(millis, next)
        } else {
            Id::new(millis, parse_part(sequence_part)?)
        }
    };

    if id == Id::ZERO {
        return Err(CmdError::msg("ERR The ID specified in XADD must be greater than 0-0"));
    }
    if id <= last {
        return Err(CmdError::msg(
            "ERR The ID specified in XADD is equal or smaller than the target stream top item",
        ));
    }
    Ok(id)
}

pub fn range(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let exists = st.db.get_stream(key)?.is_some();
    let start = parse_bound(arg(args, 2)?, false)?;
    let end = parse_bound(arg(args, 3)?, true)?;
    if !exists {
        return Ok(Some(resp::empty_array()));
    }
    let matches: Vec<Vec<u8>> = match st.db.get_stream(key)? {
        Some(stream) => stream
            .entries
            .iter()
            .filter(|e| e.id >= start && e.id <= end)
            .map(encode)
            .collect(),
        None => Vec::new(),
    };
    Ok(Some(resp::array(matches)))
}

/// XREAD [BLOCK ms] [COUNT n] STREAMS key1 key2 ... id1 id2 ...
pub fn read(ctx: &mut Ctx<'_>, args: &[Vec<u8>]) -> CmdResult {
    let mut block_millis: Option<i64> = None;
    let mut streams_at: Option<usize> = None;
    let mut i = 1;
    while i < args.len() && streams_at.is_none() {
        match upper(&args[i]).as_str() {
            "BLOCK" => {
                i += 1;
                block_millis = Some(int_arg(args, i)?);
            }
            "COUNT" => i += 1, // accepted, but we always return everything
            "STREAMS" => streams_at = Some(i),
            _ => return Err(CmdError::msg("ERR syntax error")),
        }
        i += 1;
    }
    let unbalanced =
        "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.";
    let streams_at = match streams_at {
        Some(s) => s,
        None => return Err(CmdError::msg(unbalanced)),
    };
    let remaining = args.len() - streams_at - 1;
    if remaining == 0 || remaining % 2 != 0 {
        return Err(CmdError::msg(unbalanced));
    }

    let count = remaining / 2;
    let keys = &args[streams_at + 1..streams_at + 1 + count];
    let mut after = Vec::with_capacity(count);
    {
        let st = ctx.st();
        for i in 0..count {
            let id = &args[streams_at + 1 + count + i];
            // $ means "only what arrives from now on", so pin it to today's last ID.
            if id.as_slice() == b"$" {
                let last = st.db.get_stream(&keys[i])?.map(|s| s.last_id).unwrap_or(Id::ZERO);
                after.push(last);
            } else {
                after.push(parse_bound(id, false)?);
            }
        }
    }

    let deadline = match block_millis {
        None | Some(0) => None,
        Some(ms) if ms < 0 => Some(Instant::now()),
        Some(ms) => Instant::now().checked_add(Duration::from_millis(ms as u64)),
    };
    loop {
        let found = new_entries(ctx.st(), keys, &after)?;
        if !found.is_empty() {
            return Ok(Some(resp::array(found)));
        }
        if block_millis.is_none() || expired(deadline) {
            return Ok(Some(resp::null_array()));
        }
        ctx.wait(deadline);
    }
}

fn new_entries(st: &mut State, keys: &[Vec<u8>], after: &[Id]) -> Result<Vec<Vec<u8>>, CmdError> {
    let mut result = Vec::new();
    for (i, key) in keys.iter().enumerate() {
        let stream = match st.db.get_stream(key)? {
            Some(s) => s,
            None => continue,
        };
        let entries: Vec<Vec<u8>> = stream.entries.iter().filter(|e| e.id > after[i]).map(encode).collect();
        if !entries.is_empty() {
            result.push(resp::array(vec![resp::bulk(key), resp::array(entries)]));
        }
    }
    Ok(result)
}

/// Range ends: - and + for the very start and end, and a bare time means all of its sequences.
fn parse_bound(text: &[u8], is_end: bool) -> Result<Id, CmdError> {
    if text == b"-" {
        return Ok(Id::ZERO);
    }
    if text == b"+" {
        return Ok(Id::MAX);
    }
    match text.iter().position(|&b| b == b'-') {
        None => Ok(Id::new(parse_part(text)?, if is_end { i64::MAX } else { 0 })),
        Some(d) => Ok(Id::new(parse_part(&text[..d])?, parse_part(&text[d + 1..])?)),
    }
}

fn parse_part(text: &[u8]) -> Result<i64, CmdError> {
    match parse_i64(text) {
        Some(v) if v >= 0 => Ok(v),
        _ => Err(CmdError::msg("ERR Invalid stream ID specified as stream command argument")),
    }
}

fn encode(entry: &Entry) -> Vec<u8> {
    resp::array(vec![resp::bulk(entry.id.to_string().as_bytes()), resp::bulk_array(&entry.fields)])
}
