//! Lists, including blocking BLPOP.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use crate::db::Database;
use crate::error::{arg, int_arg, parse_f64, parse_i32, rest, CmdError, CmdResult};
use crate::resp;
use crate::server::{expired, Ctx, State};

use super::record_write;

pub fn push(st: &mut State, args: &[Vec<u8>], at_front: bool) -> CmdResult {
    let key = arg(args, 1)?;
    let values = rest(args, 2)?;
    if values.is_empty() {
        return Err(CmdError::WrongArgs);
    }
    let list = st.db.list_or_create(key)?;
    for value in values {
        if at_front {
            list.push_front(value.clone()); // so LPUSH a b c gives c b a, like Redis
        } else {
            list.push_back(value.clone());
        }
    }
    let length = list.len();
    st.db.touch(key);
    Ok(Some(resp::integer(length as i64)))
}

pub fn range(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let length = match st.db.get_list(key)? {
        None => return Ok(Some(resp::empty_array())),
        Some(list) => list.len(),
    };
    let start = int_arg(args, 2)?;
    let stop = int_arg(args, 3)?;
    let (from, to) = match resolve_range(start, stop, length) {
        None => return Ok(Some(resp::empty_array())),
        Some(bounds) => bounds,
    };
    let items: Vec<Vec<u8>> = match st.db.get_list(key)? {
        Some(list) => list.iter().skip(from).take(to + 1 - from).cloned().collect(),
        None => Vec::new(),
    };
    Ok(Some(resp::bulk_array(&items)))
}

pub fn len(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let length = st.db.get_list(key)?.map(|l| l.len()).unwrap_or(0);
    Ok(Some(resp::integer(length as i64)))
}

pub fn pop(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let exists = st.db.get_list(key)?.is_some();
    if args.len() < 3 {
        if !exists {
            return Ok(Some(resp::null_bulk()));
        }
        let taken = remove_first(&mut st.db, key, 1);
        return Ok(Some(resp::bulk_opt(taken.first().map(|v| v.as_slice()))));
    }

    let count = parse_i32(&args[2])?;
    if count < 0 {
        return Err(CmdError::msg("ERR value is out of range, must be positive"));
    }
    if !exists {
        return Ok(Some(resp::null_array()));
    }
    let taken = remove_first(&mut st.db, key, count as usize);
    Ok(Some(resp::bulk_array(&taken)))
}

pub fn blocking_pop(ctx: &mut Ctx<'_>, args: &[Vec<u8>]) -> CmdResult {
    if args.len() < 3 {
        return Err(CmdError::WrongArgs);
    }
    let keys = &args[1..args.len() - 1];
    let seconds = match parse_f64(&args[args.len() - 1]) {
        Some(s) => s,
        None => return Err(CmdError::msg("ERR timeout is not a float or out of range")),
    };
    if seconds < 0.0 {
        return Err(CmdError::msg("ERR timeout is negative"));
    }

    // Whoever has waited longest for a key gets its next element.
    let ticket = {
        let st = ctx.st();
        st.next_ticket += 1;
        let ticket = st.next_ticket;
        for key in keys {
            st.list_waiters.entry(key.clone()).or_insert_with(VecDeque::new).push_back(ticket);
        }
        ticket
    };
    let deadline = if seconds == 0.0 {
        None
    } else {
        let millis = (seconds * 1000.0).ceil() as u64;
        Instant::now().checked_add(Duration::from_millis(millis))
    };

    let result = wait_for_element(ctx, keys, ticket, deadline);

    let st = ctx.st();
    for key in keys {
        let now_empty = match st.list_waiters.get_mut(key.as_slice()) {
            Some(queue) => {
                queue.retain(|t| *t != ticket);
                queue.is_empty()
            }
            None => false,
        };
        if now_empty {
            st.list_waiters.remove(key.as_slice());
        }
    }
    // The next client in line may be able to go now; the dispatcher wakes everyone.
    result
}

fn wait_for_element(ctx: &mut Ctx<'_>, keys: &[Vec<u8>], ticket: u64, deadline: Option<Instant>) -> CmdResult {
    loop {
        for key in keys {
            let st = ctx.st();
            let has_list = st.db.get_list(key)?.is_some();
            let first_in_line = st.list_waiters.get(key.as_slice()).and_then(|q| q.front().copied()) == Some(ticket);
            if has_list && first_in_line {
                let taken = remove_first(&mut st.db, key, 1);
                let value = taken.into_iter().next().unwrap_or_default();
                // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                record_write(st, &[b"LPOP".to_vec(), key.clone()]);
                return Ok(Some(resp::bulk_array(&[key.as_slice(), value.as_slice()])));
            }
        }
        if expired(deadline) {
            return Ok(Some(resp::null_array()));
        }
        ctx.wait(deadline);
    }
}

/// Takes up to `count` elements off the front, deleting the list once it's empty.
fn remove_first(db: &mut Database, key: &[u8], count: usize) -> Vec<Vec<u8>> {
    let (taken, now_empty) = match db.get_list(key) {
        Ok(Some(list)) => {
            let n = count.min(list.len());
            let taken: Vec<Vec<u8>> = list.drain(..n).collect();
            (taken, list.is_empty())
        }
        _ => (Vec::new(), false),
    };
    if now_empty {
        db.remove(key); // Redis never keeps an empty list around
    } else {
        db.touch(key);
    }
    taken
}

/// Turns Redis-style inclusive start and stop indexes, where negative values
/// count back from the end, into real ones. `None` means the range is empty.
pub fn resolve_range(start: i64, stop: i64, length: usize) -> Option<(usize, usize)> {
    let length = length as i64;
    let mut start = start;
    let mut stop = stop;
    if start < 0 {
        start = (length + start).max(0);
    }
    if stop < 0 {
        stop = length + stop;
    }
    stop = stop.min(length - 1);
    if start >= length || start > stop {
        return None;
    }
    Some((start as usize, stop as usize))
}
