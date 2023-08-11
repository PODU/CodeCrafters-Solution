//! Reads commands off a connection, keeping count of the bytes for replication offsets.
//!
//! The reader keeps its own buffer, so bytes that arrive together with something
//! else (like a snapshot followed by the first propagated commands) are never lost.

use std::io::{self, ErrorKind, Read};

const BUFFER_SIZE: usize = 64 * 1024;

pub struct RespReader<R: Read> {
    inner: R,
    buf: Vec<u8>,
    pos: usize,
    len: usize,
    bytes_read: u64,
}

fn eof(what: &str) -> io::Error {
    io::Error::new(ErrorKind::UnexpectedEof, what.to_string())
}

fn protocol(what: &str) -> io::Error {
    io::Error::new(ErrorKind::InvalidData, what.to_string())
}

impl<R: Read> RespReader<R> {
    pub fn new(inner: R) -> RespReader<R> {
        RespReader { inner, buf: vec![0u8; BUFFER_SIZE], pos: 0, len: 0, bytes_read: 0 }
    }

    pub fn bytes_read(&self) -> u64 {
        self.bytes_read
    }

    /// Makes sure there's at least one unread byte. False once the other side hangs up.
    fn fill(&mut self) -> io::Result<bool> {
        if self.pos < self.len {
            return Ok(true);
        }
        loop {
            match self.inner.read(&mut self.buf) {
                Ok(0) => return Ok(false),
                Ok(n) => {
                    self.pos = 0;
                    self.len = n;
                    return Ok(true);
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    }

    fn read_byte(&mut self) -> io::Result<Option<u8>> {
        if !self.fill()? {
            return Ok(None);
        }
        let b = self.buf[self.pos];
        self.pos += 1;
        self.bytes_read += 1;
        Ok(Some(b))
    }

    fn read_exactly(&mut self, length: usize) -> io::Result<Vec<u8>> {
        let mut data = Vec::with_capacity(length);
        while data.len() < length {
            if !self.fill()? {
                return Err(eof("connection closed mid-value"));
            }
            let take = (length - data.len()).min(self.len - self.pos);
            data.extend_from_slice(&self.buf[self.pos..self.pos + take]);
            self.pos += take;
        }
        self.bytes_read += length as u64;
        Ok(data)
    }

    /// One line, without its line ending.
    pub fn read_line(&mut self) -> io::Result<Vec<u8>> {
        let mut line = Vec::new();
        loop {
            match self.read_byte()? {
                None => return Err(eof("connection closed mid-line")),
                Some(b'\n') => break,
                Some(b) => line.push(b),
            }
        }
        if line.last() == Some(&b'\r') {
            line.pop();
        }
        Ok(line)
    }

    fn read_number(&mut self) -> io::Result<i64> {
        let line = self.read_line()?;
        std::str::from_utf8(&line)
            .ok()
            .and_then(|s| s.parse::<i64>().ok())
            .ok_or_else(|| protocol("protocol error: bad number"))
    }

    fn read_length(&mut self) -> io::Result<usize> {
        let n = self.read_number()?;
        if n < 0 || n > i32::MAX as i64 {
            return Err(protocol("protocol error: bad length"));
        }
        Ok(n as usize)
    }

    fn expect(&mut self, expected: u8) -> io::Result<()> {
        match self.read_byte()? {
            Some(b) if b == expected => Ok(()),
            _ => Err(protocol("protocol error: unexpected byte")),
        }
    }

    /// The next command as a list of arguments, or `None` once the other side hangs up.
    pub fn read_command(&mut self) -> io::Result<Option<Vec<Vec<u8>>>> {
        let first = match self.read_byte()? {
            None => return Ok(None),
            Some(b) => b,
        };
        if first != b'*' {
            // An "inline" command, which is what you get from typing into telnet or nc.
            let mut line = vec![first];
            line.extend_from_slice(&self.read_line()?);
            let words: Vec<Vec<u8>> = line
                .split(|b| b.is_ascii_whitespace() || *b == 0x0b)
                .filter(|w| !w.is_empty())
                .map(|w| w.to_vec())
                .collect();
            return Ok(Some(words));
        }

        let count = self.read_length()?;
        let mut args = Vec::with_capacity(count.min(1024));
        for _ in 0..count {
            self.expect(b'$')?;
            let length = self.read_length()?;
            args.push(self.read_exactly(length)?);
            self.read_exactly(2)?;
        }
        Ok(Some(args))
    }

    /// The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing CRLF.
    pub fn read_snapshot(&mut self) -> io::Result<Vec<u8>> {
        self.expect(b'$')?;
        let length = self.read_length()?;
        self.read_exactly(length)
    }
}
