//! Bitmaps aren't a type of their own. They're ordinary strings read and written
//! one bit at a time, and bit 0 is the highest bit of the first byte.

use crate::db::{Database, Value};
use crate::error::{arg, int_arg, parse_i64, rest, upper, CmdError, CmdResult};
use crate::resp;
use crate::server::State;

// Real Redis stops at 512MB strings, which is 2^32 bits.
const MAX_OFFSET: i64 = (1i64 << 32) - 1;

pub fn set_bit(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let offset = parse_offset(arg(args, 2)?)?;
    let bit = arg(args, 3)?;
    if bit != b"0" && bit != b"1" {
        return Err(CmdError::msg("ERR bit is not an integer or out of range"));
    }

    let mut bytes = bytes_of(&mut st.db, key)?;
    let index = (offset >> 3) as usize;
    if index >= bytes.len() {
        bytes.resize(index + 1, 0); // new bytes come in as zeros
    }
    let mask: u8 = 0x80 >> (offset & 7);
    let previous = if bytes[index] & mask != 0 { 1 } else { 0 };
    if bit == b"1" {
        bytes[index] |= mask;
    } else {
        bytes[index] &= !mask;
    }
    st.db.put(key, Value::Str(bytes));
    Ok(Some(resp::integer(previous)))
}

pub fn get_bit(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let bytes = bytes_of(&mut st.db, arg(args, 1)?)?;
    let offset = parse_offset(arg(args, 2)?)?;
    let index = (offset >> 3) as usize;
    if index >= bytes.len() {
        return Ok(Some(resp::integer(0)));
    }
    let mask: u8 = 0x80 >> (offset & 7);
    Ok(Some(resp::integer(if bytes[index] & mask != 0 { 1 } else { 0 })))
}

pub fn strlen(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let bytes = bytes_of(&mut st.db, arg(args, 1)?)?;
    Ok(Some(resp::integer(bytes.len() as i64)))
}

pub fn bit_count(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let bytes = bytes_of(&mut st.db, arg(args, 1)?)?;
    let length = bytes.len() as i64;
    let mut start: i64 = 0;
    let mut end: i64 = length - 1;
    if args.len() >= 4 {
        // Byte positions, inclusive, and negative ones count back from the end.
        start = clamp(int_arg(args, 2)?, length);
        end = clamp(int_arg(args, 3)?, length).min(length - 1);
    }

    let mut count: i64 = 0;
    let mut i = start;
    while i <= end {
        count += bytes[i as usize].count_ones() as i64;
        i += 1;
    }
    Ok(Some(resp::integer(count)))
}

pub fn bit_op(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let operation = upper(arg(args, 1)?);
    let destination = arg(args, 2)?;
    let sources = rest(args, 3)?;
    if sources.is_empty() {
        return Err(CmdError::WrongArgs);
    }
    if operation == "NOT" && sources.len() != 1 {
        return Err(CmdError::msg("ERR BITOP NOT must be called with a single source key."));
    }

    let mut inputs: Vec<Vec<u8>> = Vec::with_capacity(sources.len());
    for source in sources {
        inputs.push(bytes_of(&mut st.db, source)?);
    }
    let length = inputs.iter().map(|input| input.len()).max().unwrap_or(0);
    let mut result = vec![0u8; length];
    for i in 0..length {
        // Shorter inputs act as if they were padded out with zero bytes.
        let mut combined = byte_at(&inputs[0], i);
        for input in &inputs[1..] {
            let b = byte_at(input, i);
            combined = match operation.as_str() {
                "AND" => combined & b,
                "OR" => combined | b,
                "XOR" => combined ^ b,
                _ => return Err(CmdError::msg("ERR syntax error")),
            };
        }
        result[i] = if operation == "NOT" { !combined } else { combined };
    }

    if length == 0 {
        st.db.remove(destination);
    } else {
        st.db.put(destination, Value::Str(result));
        st.db.expire_at(destination, None);
    }
    Ok(Some(resp::integer(length as i64)))
}

fn bytes_of(db: &mut Database, key: &[u8]) -> Result<Vec<u8>, CmdError> {
    Ok(db.get_str(key)?.cloned().unwrap_or_default())
}

fn byte_at(bytes: &[u8], index: usize) -> u8 {
    if index < bytes.len() { bytes[index] } else { 0 }
}

fn clamp(index: i64, length: i64) -> i64 {
    let index = if index < 0 { index.wrapping_add(length) } else { index };
    index.min(i32::MAX as i64).max(0)
}

fn parse_offset(text: &[u8]) -> Result<i64, CmdError> {
    match parse_i64(text) {
        Some(offset) if (0..=MAX_OFFSET).contains(&offset) => Ok(offset),
        _ => Err(CmdError::msg("ERR bit offset is not an integer or out of range")),
    }
}
