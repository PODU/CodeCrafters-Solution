//! Reads big-endian numbers and SQLite varints out of a byte slice, moving forward as it goes.
//!
//! The data comes straight from the file, so a corrupt file can point a read
//! past the end of the slice. Every read checks for that and returns an error.

use crate::{Error, Result};

pub struct Cursor<'a> {
    data: &'a [u8],
    pub position: usize,
}

impl<'a> Cursor<'a> {
    pub fn new(data: &'a [u8], position: usize) -> Self {
        Cursor { data, position }
    }

    pub fn u8(&mut self) -> Result<u8> {
        let byte = *self.data.get(self.position).ok_or_else(out_of_bounds)?;
        self.position += 1;
        Ok(byte)
    }

    pub fn u16(&mut self) -> Result<u16> {
        Ok(u16::from_be_bytes([self.u8()?, self.u8()?]))
    }

    pub fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes([self.u8()?, self.u8()?, self.u8()?, self.u8()?]))
    }

    /// A signed big-endian integer of 1 to 8 bytes, as used in records.
    pub fn signed(&mut self, bytes: usize) -> Result<i64> {
        let mut value = i64::from(self.u8()? as i8); // the first byte keeps its sign
        for _ in 1..bytes {
            value = (value << 8) | i64::from(self.u8()?);
        }
        Ok(value)
    }

    /// A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
    /// uses its high bit to say "more follows". A ninth byte, if there is one,
    /// gives all 8 of its bits.
    pub fn varint(&mut self) -> Result<i64> {
        let mut value: u64 = 0;
        for _ in 0..8 {
            let byte = self.u8()?;
            value = (value << 7) | u64::from(byte & 0x7F);
            if byte & 0x80 == 0 {
                return Ok(value as i64);
            }
        }
        Ok(((value << 8) | u64::from(self.u8()?)) as i64)
    }

    pub fn take(&mut self, length: usize) -> Result<&'a [u8]> {
        let end = self.position.checked_add(length).ok_or_else(out_of_bounds)?;
        let bytes = self.data.get(self.position..end).ok_or_else(out_of_bounds)?;
        self.position = end;
        Ok(bytes)
    }
}

fn out_of_bounds() -> Error {
    Error::new("database disk image is malformed (read past the end of a page or record)")
}
