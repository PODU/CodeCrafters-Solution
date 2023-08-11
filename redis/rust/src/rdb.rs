//! Reads RDB snapshots. Only string values are supported, which covers the
//! challenge. The layout is described at https://rdb.fnordig.de/file_format.html

use std::io::{self, ErrorKind};
use std::path::Path;

use crate::db::{now_millis, Database, Value};

const METADATA: u8 = 0xFA;
const RESIZE_DB: u8 = 0xFB;
const EXPIRE_MILLIS: u8 = 0xFC;
const EXPIRE_SECONDS: u8 = 0xFD;
const SELECT_DB: u8 = 0xFE;
const END: u8 = 0xFF;
const STRING_VALUE: u8 = 0x00;

fn bad(what: &str) -> io::Error {
    io::Error::new(ErrorKind::InvalidData, what.to_string())
}

/// A missing file just means we start out empty.
pub fn load_file(path: &Path, db: &mut Database) -> io::Result<()> {
    if !path.is_file() {
        return Ok(());
    }
    let data = std::fs::read(path)?;
    load_bytes(&data, db)
}

pub fn load_bytes(data: &[u8], db: &mut Database) -> io::Result<()> {
    Parser { data, pos: 0 }.read_into(db)
}

struct Parser<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn take(&mut self, n: usize) -> io::Result<&'a [u8]> {
        if self.data.len() - self.pos < n {
            return Err(bad("RDB data ended early"));
        }
        let data: &'a [u8] = self.data;
        let slice = &data[self.pos..self.pos + n];
        self.pos += n;
        Ok(slice)
    }

    fn byte(&mut self) -> io::Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn peek(&self) -> io::Result<u8> {
        self.data.get(self.pos).copied().ok_or_else(|| bad("RDB data ended early"))
    }

    fn read_into(&mut self, db: &mut Database) -> io::Result<()> {
        let header = self.take(9)?;
        if !header.starts_with(b"REDIS") {
            return Err(bad("not an RDB file"));
        }

        let mut expires_at: Option<i64> = None;
        while self.pos < self.data.len() {
            let opcode = self.byte()?;
            match opcode {
                METADATA => {
                    self.read_string()?; // name
                    self.read_string()?; // value
                }
                SELECT_DB => {
                    self.read_length()?;
                }
                RESIZE_DB => {
                    self.read_length()?; // how many keys
                    self.read_length()?; // how many of them expire
                }
                EXPIRE_SECONDS => {
                    let b = self.take(4)?;
                    let seconds = u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
                    expires_at = Some(seconds as i64 * 1000);
                }
                EXPIRE_MILLIS => {
                    let b = self.take(8)?;
                    let mut raw = [0u8; 8];
                    raw.copy_from_slice(b);
                    expires_at = Some(i64::from_le_bytes(raw));
                }
                END => return Ok(()), // a checksum follows, which we don't bother checking
                STRING_VALUE => {
                    let key = self.read_string()?;
                    let value = self.read_string()?;
                    let live = match expires_at {
                        Some(deadline) => deadline > now_millis(),
                        None => true,
                    };
                    if live {
                        db.put(&key, Value::Str(value));
                        db.expire_at(&key, expires_at);
                    }
                    expires_at = None;
                }
                other => return Err(bad(&format!("unsupported RDB value type {}", other))),
            }
        }
        Ok(())
    }

    /// The top two bits of the first byte say how the length is stored: 6 bits,
    /// 14 bits, or a full 4 bytes (big endian). 0b11 means a special string encoding.
    fn read_length(&mut self) -> io::Result<usize> {
        let first = self.byte()?;
        match first >> 6 {
            0 => Ok((first & 0x3F) as usize),
            1 => {
                let second = self.byte()?;
                Ok((((first & 0x3F) as usize) << 8) | second as usize)
            }
            2 => {
                let b = self.take(4)?;
                Ok(u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize)
            }
            _ => Err(bad("expected a length but found a special encoding")),
        }
    }

    fn read_string(&mut self) -> io::Result<Vec<u8>> {
        let first = self.peek()?;
        if first >> 6 == 3 {
            self.pos += 1;
            // Small numbers are stored as little-endian integers rather than text.
            let number: i64 = match first & 0x3F {
                0 => self.byte()? as i8 as i64,
                1 => {
                    let b = self.take(2)?;
                    i16::from_le_bytes([b[0], b[1]]) as i64
                }
                2 => {
                    let b = self.take(4)?;
                    i32::from_le_bytes([b[0], b[1], b[2], b[3]]) as i64
                }
                _ => return Err(bad("LZF-compressed strings aren't supported")),
            };
            return Ok(number.to_string().into_bytes());
        }
        let length = self.read_length()?;
        Ok(self.take(length)?.to_vec())
    }
}
