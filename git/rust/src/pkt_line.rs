//! Git's pkt-line framing: four hex digits giving the length (including those
//! four digits), then the data. "0000" is a flush packet that marks the end of
//! a section, and it carries no data.

use anyhow::{Context, Result, bail};

pub struct PktLines<'a> {
    data: &'a [u8],
    position: usize,
}

impl<'a> PktLines<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        PktLines { data, position: 0 }
    }

    pub fn has_more(&self) -> bool {
        self.position + 4 <= self.data.len()
    }

    /// The next line's data, or None for a flush packet.
    pub fn next_line(&mut self) -> Result<Option<&'a [u8]>> {
        let header = &self.data[self.position..self.position + 4];
        let length = std::str::from_utf8(header)
            .ok()
            .and_then(|text| usize::from_str_radix(text, 16).ok())
            .with_context(|| format!("malformed pkt-line at byte {}", self.position))?;
        if length == 0 {
            self.position += 4;
            return Ok(None);
        }
        if length < 4 || self.position + length > self.data.len() {
            bail!("malformed pkt-line at byte {}", self.position);
        }
        let line = &self.data[self.position + 4..self.position + length];
        self.position += length;
        Ok(Some(line))
    }

    /// Whatever comes after the lines read so far. The packfile, after the upload-pack NAK.
    pub fn rest(&self) -> &'a [u8] {
        &self.data[self.position..]
    }
}

pub fn write(out: &mut Vec<u8>, line: &str) {
    out.extend_from_slice(format!("{:04x}", line.len() + 4).as_bytes());
    out.extend_from_slice(line.as_bytes());
}

pub fn write_flush(out: &mut Vec<u8>) {
    out.extend_from_slice(b"0000");
}
