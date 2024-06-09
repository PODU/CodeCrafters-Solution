//! A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>

use crate::Result;
use crate::sha1::parse_hex;

const HASH_PREFIX: &str = "urn:btih:";

pub struct Magnet {
    pub info_hash: [u8; 20],
    #[allow(dead_code)] // parsed for completeness, but no command prints it
    pub name: Option<String>,
    pub tracker_url: Option<String>,
}

impl Magnet {
    pub fn parse(link: &str) -> Result<Magnet> {
        let Some(query) = link.strip_prefix("magnet:?") else {
            return Err(format!("not a magnet link: {link}").into());
        };
        let mut info_hash = None;
        let mut name = None;
        let mut tracker = None;
        for parameter in query.split('&') {
            let Some((key, value)) = parameter.split_once('=') else {
                continue;
            };
            let value = url_decode(value)?;
            match key {
                "xt" => {
                    if let Some(hex) = value.strip_prefix(HASH_PREFIX) {
                        let bytes = parse_hex(hex).ok_or_else(|| format!("bad info hash in magnet link: {hex}"))?;
                        let hash: [u8; 20] = bytes
                            .try_into()
                            .map_err(|_| format!("info hash in magnet link isn't 20 bytes: {hex}"))?;
                        info_hash = Some(hash);
                    }
                }
                "dn" => name = Some(value),
                "tr" => {
                    // we only use the first tracker
                    if tracker.is_none() {
                        tracker = Some(value);
                    }
                }
                _ => {}
            }
        }
        let info_hash = info_hash.ok_or("magnet link has no xt=urn:btih: info hash")?;
        Ok(Magnet { info_hash, name, tracker_url: tracker })
    }

    pub fn tracker(&self) -> Result<&str> {
        self.tracker_url
            .as_deref()
            .ok_or_else(|| "magnet link has no tracker (tr=) and DHT isn't supported".into())
    }
}

/// Decodes application/x-www-form-urlencoded text: '+' is a space and %XX is a byte, read as UTF-8.
fn url_decode(text: &str) -> Result<String> {
    let input = text.as_bytes();
    let mut bytes = Vec::with_capacity(input.len());
    let mut i = 0;
    while i < input.len() {
        match input[i] {
            b'+' => {
                bytes.push(b' ');
                i += 1;
            }
            b'%' => {
                let byte = input
                    .get(i + 1..i + 3)
                    .filter(|pair| pair.iter().all(u8::is_ascii_hexdigit))
                    .and_then(|pair| std::str::from_utf8(pair).ok())
                    .and_then(|pair| u8::from_str_radix(pair, 16).ok())
                    .ok_or_else(|| format!("illegal % escape in magnet link: {text}"))?;
                bytes.push(byte);
                i += 3;
            }
            other => {
                bytes.push(other);
                i += 1;
            }
        }
    }
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}
