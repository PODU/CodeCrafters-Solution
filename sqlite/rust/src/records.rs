//! The record format, which is how SQLite stores a row: a header listing each
//! column's "serial type", then the column values back to back.
//! https://www.sqlite.org/fileformat.html#record_format

use crate::cursor::Cursor;
use crate::database::TextEncoding;
use crate::values::Value;
use crate::{Error, Result};

pub fn decode(payload: &[u8], text_encoding: TextEncoding) -> Result<Vec<Value>> {
    let mut header = Cursor::new(payload, 0);
    let header_size = header.varint()? as usize; // this count includes the varint itself
    let mut serial_types = Vec::new();
    while header.position < header_size {
        serial_types.push(header.varint()? as u64);
    }

    let mut body = Cursor::new(payload, header_size);
    serial_types
        .into_iter()
        .map(|serial_type| read_value(&mut body, serial_type, text_encoding))
        .collect()
}

fn read_value(body: &mut Cursor, serial_type: u64, text_encoding: TextEncoding) -> Result<Value> {
    Ok(match serial_type {
        0 => Value::Null,
        1 => Value::Integer(body.signed(1)?),
        2 => Value::Integer(body.signed(2)?),
        3 => Value::Integer(body.signed(3)?),
        4 => Value::Integer(body.signed(4)?),
        5 => Value::Integer(body.signed(6)?),
        6 => Value::Integer(body.signed(8)?),
        7 => Value::Real(f64::from_bits(body.signed(8)? as u64)),
        8 => Value::Integer(0), // the constants 0 and 1 take no space in the body at all
        9 => Value::Integer(1),
        10 | 11 => return Err(Error::new(format!("reserved serial type {serial_type}"))),
        // From 12 up: even numbers are blobs, odd numbers are text.
        _ if serial_type.is_multiple_of(2) => Value::Blob(body.take(((serial_type - 12) / 2) as usize)?.to_vec()),
        _ => Value::Text(text_encoding.decode(body.take(((serial_type - 13) / 2) as usize)?)),
    })
}
