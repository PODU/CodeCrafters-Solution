//! Kafka's primitive types. Everything is big-endian. "Compact" types belong to
//! the newer flexible versions: their lengths are unsigned varints holding
//! length + 1, so 0 can mean null.

use anyhow::{Result, anyhow, bail};

/// Reads primitives from a byte slice, failing cleanly on truncated input.
pub struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    pub fn position(&self) -> usize {
        self.pos
    }

    pub fn set_position(&mut self, pos: usize) -> Result<()> {
        if pos > self.data.len() {
            bail!("position {pos} is past the end of {} bytes", self.data.len());
        }
        self.pos = pos;
        Ok(())
    }

    pub fn bytes(&mut self, count: usize) -> Result<&'a [u8]> {
        let end = self
            .pos
            .checked_add(count)
            .filter(|&end| end <= self.data.len())
            .ok_or_else(|| anyhow!("wanted {count} bytes at {}, only {} left", self.pos, self.data.len() - self.pos))?;
        let bytes = &self.data[self.pos..end];
        self.pos = end;
        Ok(bytes)
    }

    fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        Ok(self.bytes(N)?.try_into()?)
    }

    pub fn int8(&mut self) -> Result<i8> {
        Ok(i8::from_be_bytes(self.array()?))
    }

    pub fn int16(&mut self) -> Result<i16> {
        Ok(i16::from_be_bytes(self.array()?))
    }

    pub fn int32(&mut self) -> Result<i32> {
        Ok(i32::from_be_bytes(self.array()?))
    }

    pub fn int64(&mut self) -> Result<i64> {
        Ok(i64::from_be_bytes(self.array()?))
    }

    pub fn uuid(&mut self) -> Result<[u8; 16]> {
        self.array()
    }

    /// Seven bits per byte, low bits first. The top bit says another byte follows.
    pub fn unsigned_varint(&mut self) -> Result<u32> {
        Ok(u32::try_from(self.unsigned_varlong()?)?)
    }

    fn unsigned_varlong(&mut self) -> Result<u64> {
        let mut value = 0u64;
        let mut shift = 0;
        loop {
            if shift > 63 {
                bail!("varint is too long");
            }
            let byte = self.int8()? as u8;
            value |= u64::from(byte & 0x7F) << shift;
            if byte & 0x80 == 0 {
                return Ok(value);
            }
            shift += 7;
        }
    }

    /// Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2...
    pub fn varint(&mut self) -> Result<i32> {
        let raw = self.unsigned_varint()?;
        Ok(((raw >> 1) as i32) ^ -((raw & 1) as i32))
    }

    pub fn varlong(&mut self) -> Result<i64> {
        let raw = self.unsigned_varlong()?;
        Ok(((raw >> 1) as i64) ^ -((raw & 1) as i64))
    }

    /// The old-style string: an int16 length, -1 for null.
    pub fn nullable_string(&mut self) -> Result<Option<String>> {
        let length = self.int16()?;
        if length < 0 {
            return Ok(None);
        }
        Ok(Some(String::from_utf8(self.bytes(length as usize)?.to_vec())?))
    }

    pub fn compact_string(&mut self) -> Result<Option<String>> {
        match self.compact_bytes()? {
            None => Ok(None),
            Some(bytes) => Ok(Some(String::from_utf8(bytes.to_vec())?)),
        }
    }

    /// Number of elements in a compact array. A null array counts as empty.
    pub fn compact_array_length(&mut self) -> Result<usize> {
        Ok(self.unsigned_varint()?.saturating_sub(1) as usize)
    }

    /// COMPACT_BYTES / COMPACT_RECORDS: raw bytes, possibly null.
    pub fn compact_bytes(&mut self) -> Result<Option<&'a [u8]>> {
        match self.unsigned_varint()? {
            0 => Ok(None),
            n => Ok(Some(self.bytes(n as usize - 1)?)),
        }
    }

    /// Tagged fields are optional extras. We don't use any, so we just step over them.
    pub fn skip_tagged_fields(&mut self) -> Result<()> {
        let count = self.unsigned_varint()?;
        for _ in 0..count {
            self.unsigned_varint()?; // tag
            let size = self.unsigned_varint()? as usize;
            self.bytes(size)?;
        }
        Ok(())
    }
}

/// Writes Kafka's primitive types. The mirror image of `Reader`.
#[derive(Default)]
pub struct Writer {
    out: Vec<u8>,
}

impl Writer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn into_bytes(self) -> Vec<u8> {
        self.out
    }

    pub fn int8(&mut self, value: i8) -> &mut Self {
        self.out.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn bool(&mut self, value: bool) -> &mut Self {
        self.int8(value as i8)
    }

    pub fn int16(&mut self, value: i16) -> &mut Self {
        self.out.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn int32(&mut self, value: i32) -> &mut Self {
        self.out.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn int64(&mut self, value: i64) -> &mut Self {
        self.out.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn bytes(&mut self, bytes: &[u8]) -> &mut Self {
        self.out.extend_from_slice(bytes);
        self
    }

    pub fn uuid(&mut self, uuid: &[u8; 16]) -> &mut Self {
        self.bytes(uuid)
    }

    pub fn unsigned_varint(&mut self, mut value: u32) -> &mut Self {
        while value & !0x7F != 0 {
            self.out.push((value & 0x7F) as u8 | 0x80);
            value >>= 7;
        }
        self.out.push(value as u8);
        self
    }

    pub fn compact_array_length(&mut self, length: usize) -> &mut Self {
        self.unsigned_varint(length as u32 + 1)
    }

    pub fn compact_string(&mut self, text: Option<&str>) -> &mut Self {
        self.compact_bytes(text.map(str::as_bytes))
    }

    /// COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1.
    pub fn compact_bytes(&mut self, bytes: Option<&[u8]>) -> &mut Self {
        match bytes {
            None => self.unsigned_varint(0),
            Some(bytes) => self.compact_array_length(bytes.len()).bytes(bytes),
        }
    }

    pub fn compact_array<T>(&mut self, items: &[T], mut write_item: impl FnMut(&mut Self, &T)) -> &mut Self {
        self.compact_array_length(items.len());
        for item in items {
            write_item(self, item);
        }
        self
    }

    pub fn compact_int32_array(&mut self, items: &[i32]) -> &mut Self {
        self.compact_array(items, |w, &item| {
            w.int32(item);
        })
    }

    /// An empty set of tagged fields, which ends every flexible-version structure.
    pub fn empty_tagged_fields(&mut self) -> &mut Self {
        self.unsigned_varint(0)
    }
}
