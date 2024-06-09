//! Bencode, the format torrent files and trackers use. Decoded values are:
//!   strings      -> `Value::Bytes` (they're often binary, like piece hashes)
//!   integers     -> `Value::Int`
//!   lists        -> `Value::List`
//!   dictionaries -> `Value::Dict`, keyed by raw bytes so every byte survives
//!
//! Dictionaries are `BTreeMap`s ordered by raw key bytes, which is exactly the
//! order bencode wants, so re-encoding gives back the exact bytes. The info hash
//! depends on that.

use std::collections::BTreeMap;

use crate::Result;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Value {
    Bytes(Vec<u8>),
    Int(i64),
    List(Vec<Value>),
    Dict(BTreeMap<Vec<u8>, Value>),
}

impl Value {
    pub fn get(&self, key: &str) -> Option<&Value> {
        match self {
            Value::Dict(map) => map.get(key.as_bytes()),
            _ => None,
        }
    }

    pub fn as_bytes(&self) -> Option<&[u8]> {
        match self {
            Value::Bytes(bytes) => Some(bytes),
            _ => None,
        }
    }

    pub fn as_int(&self) -> Option<i64> {
        match self {
            Value::Int(number) => Some(*number),
            _ => None,
        }
    }

    /// Builds a dictionary from string keys, for the small messages we send.
    pub fn dict(entries: Vec<(&str, Value)>) -> Value {
        Value::Dict(
            entries
                .into_iter()
                .map(|(key, value)| (key.as_bytes().to_vec(), value))
                .collect(),
        )
    }
}

struct Decoder<'a> {
    data: &'a [u8],
    position: usize,
}

/// Decodes a whole buffer, which must hold exactly one value.
pub fn decode(data: &[u8]) -> Result<Value> {
    let mut decoder = Decoder { data, position: 0 };
    let value = decoder.next()?;
    if decoder.position != data.len() {
        return Err(format!("trailing data after bencoded value at byte {}", decoder.position).into());
    }
    Ok(value)
}

/// Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it.
pub fn decode_prefix(data: &[u8]) -> Result<(Value, usize)> {
    let mut decoder = Decoder { data, position: 0 };
    let value = decoder.next()?;
    Ok((value, decoder.position))
}

impl Decoder<'_> {
    fn peek(&self) -> Result<u8> {
        self.data
            .get(self.position)
            .copied()
            .ok_or_else(|| "unexpected end of bencoded data".into())
    }

    fn next(&mut self) -> Result<Value> {
        match self.peek()? {
            b'i' => {
                self.position += 1;
                let text = self.read_until(b'e')?;
                let number = text
                    .parse::<i64>()
                    .map_err(|_| format!("bad bencoded integer \"{text}\""))?;
                Ok(Value::Int(number))
            }
            b'l' => {
                self.position += 1;
                let mut list = Vec::new();
                while self.peek()? != b'e' {
                    list.push(self.next()?);
                }
                self.position += 1;
                Ok(Value::List(list))
            }
            b'd' => {
                self.position += 1;
                let mut map = BTreeMap::new();
                while self.peek()? != b'e' {
                    let key = match self.next()? {
                        Value::Bytes(key) => key,
                        _ => return Err("dictionary key isn't a string".into()),
                    };
                    let value = self.next()?;
                    map.insert(key, value);
                }
                self.position += 1;
                Ok(Value::Dict(map))
            }
            b'0'..=b'9' => {
                let text = self.read_until(b':')?;
                let length = text
                    .parse::<usize>()
                    .map_err(|_| format!("bad bencoded string length \"{text}\""))?;
                let end = self
                    .position
                    .checked_add(length)
                    .filter(|&end| end <= self.data.len())
                    .ok_or("string runs past the end of the data")?;
                let bytes = self.data[self.position..end].to_vec();
                self.position = end;
                Ok(Value::Bytes(bytes))
            }
            other => Err(format!("unexpected byte '{}' at position {}", other as char, self.position).into()),
        }
    }

    fn read_until(&mut self, terminator: u8) -> Result<String> {
        let start = self.position;
        while self.peek()? != terminator {
            self.position += 1;
        }
        let text = String::from_utf8_lossy(&self.data[start..self.position]).into_owned();
        self.position += 1;
        Ok(text)
    }
}

pub fn encode(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    write(value, &mut out);
    out
}

fn write(value: &Value, out: &mut Vec<u8>) {
    match value {
        Value::Bytes(bytes) => write_bytes(bytes, out),
        Value::Int(number) => out.extend_from_slice(format!("i{number}e").as_bytes()),
        Value::List(list) => {
            out.push(b'l');
            for item in list {
                write(item, out);
            }
            out.push(b'e');
        }
        Value::Dict(map) => {
            out.push(b'd');
            for (key, item) in map {
                write_bytes(key, out);
                write(item, out);
            }
            out.push(b'e');
        }
    }
}

fn write_bytes(bytes: &[u8], out: &mut Vec<u8>) {
    out.extend_from_slice(bytes.len().to_string().as_bytes());
    out.push(b':');
    out.extend_from_slice(bytes);
}
