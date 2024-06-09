//! Asks an HTTP tracker which peers have the torrent. The HTTP client is a
//! small hand-written one over `TcpStream`, which is all a tracker needs.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::time::Duration;

use crate::Result;
use crate::bencode::{self, Value};
use crate::peer;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_REDIRECTS: usize = 5;

pub fn peers(tracker_url: &str, info_hash: &[u8; 20], bytes_left: u64) -> Result<Vec<SocketAddr>> {
    let query = format!(
        "info_hash={}&peer_id={}&port=6881&uploaded=0&downloaded=0&left={}&compact=1",
        percent_encode(info_hash),
        peer::our_peer_id(),
        bytes_left
    );
    let separator = if tracker_url.contains('?') { '&' } else { '?' };
    let (status, body) = http_get(&format!("{tracker_url}{separator}{query}"))?;
    if status != 200 {
        return Err(format!("tracker answered with HTTP {status}").into());
    }

    let answer = bencode::decode(&body)?;
    if let Some(reason) = answer.get("failure reason").and_then(Value::as_bytes) {
        return Err(format!("tracker refused: {}", String::from_utf8_lossy(reason)).into());
    }
    let compact = answer
        .get("peers")
        .and_then(Value::as_bytes)
        .ok_or("tracker didn't send a compact peer list")?;
    Ok(decode_compact_peers(compact))
}

/// Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
fn decode_compact_peers(compact: &[u8]) -> Vec<SocketAddr> {
    compact
        .chunks_exact(6)
        .map(|peer| {
            let address = [peer[0], peer[1], peer[2], peer[3]];
            SocketAddr::from((address, u16::from_be_bytes([peer[4], peer[5]])))
        })
        .collect()
}

/// URL-encodes raw bytes. The info hash is binary, so it can't go through a text encoder.
fn percent_encode(bytes: &[u8]) -> String {
    let mut encoded = String::new();
    for &byte in bytes {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

/// Connects to the first address the host resolves to that answers.
pub fn connect(host: &str, port: u16, timeout: Duration) -> Result<TcpStream> {
    let mut last_error = None;
    for address in (host, port).to_socket_addrs()? {
        match TcpStream::connect_timeout(&address, timeout) {
            Ok(stream) => return Ok(stream),
            Err(error) => last_error = Some(error),
        }
    }
    Err(match last_error {
        Some(error) => error.into(),
        None => format!("couldn't resolve {host}").into(),
    })
}

struct Url {
    host: String,
    port: u16,
    /// Host header value: host plus the port if it was given.
    authority: String,
    /// Path and query, ready for the request line.
    target: String,
}

fn parse_url(url: &str) -> Result<Url> {
    let lower = url.to_ascii_lowercase();
    if lower.starts_with("https://") {
        return Err(format!("HTTPS trackers aren't supported: {url}").into());
    }
    if !lower.starts_with("http://") {
        return Err(format!("only HTTP trackers are supported: {url}").into());
    }
    let rest = &url["http://".len()..];
    let rest = rest.split('#').next().unwrap_or_default();
    let split = rest.find(&['/', '?'][..]).unwrap_or(rest.len());
    let (authority, target) = rest.split_at(split);
    let target = if target.is_empty() {
        "/".to_string()
    } else if target.starts_with('?') {
        format!("/{target}")
    } else {
        target.to_string()
    };
    let authority = authority.rsplit('@').next().unwrap_or(authority); // drop any user:password@

    let bad_port = |port: &str| format!("bad port \"{port}\" in tracker URL {url}");
    let (host, port) = if let Some(bracketed) = authority.strip_prefix('[') {
        // IPv6 literal: [::1]:8080
        let end = bracketed.find(']').ok_or_else(|| format!("bad tracker URL: {url}"))?;
        let port = match bracketed[end + 1..].strip_prefix(':') {
            Some(port) if !port.is_empty() => port.parse::<u16>().map_err(|_| bad_port(port))?,
            _ => 80,
        };
        (&bracketed[..end], port)
    } else {
        match authority.rsplit_once(':') {
            Some((host, port)) if !port.is_empty() => (host, port.parse::<u16>().map_err(|_| bad_port(port))?),
            Some((host, _)) => (host, 80),
            None => (authority, 80),
        }
    };
    if host.is_empty() {
        return Err(format!("tracker URL has no host: {url}").into());
    }
    Ok(Url {
        host: host.to_string(),
        port,
        authority: authority.to_string(),
        target,
    })
}

/// Follows redirects; returns the final status and body.
fn http_get(url: &str) -> Result<(u16, Vec<u8>)> {
    let mut url = url.to_string();
    for _ in 0..=MAX_REDIRECTS {
        let target = parse_url(&url)?;
        let (status, headers, body) = fetch(&target)?;
        if matches!(status, 301 | 302 | 303 | 307 | 308) {
            if let Some(location) = header(&headers, "location") {
                url = if location.contains("://") {
                    location.to_string()
                } else if location.starts_with('/') {
                    format!("http://{}{location}", target.authority)
                } else {
                    // Relative to the current path's directory.
                    let path = target.target.split('?').next().unwrap_or("/");
                    let directory = &path[..path.rfind('/').map_or(0, |slash| slash + 1)];
                    format!("http://{}{directory}{location}", target.authority)
                };
                continue;
            }
        }
        return Ok((status, body));
    }
    Err("tracker redirected too many times".into())
}

type Headers = Vec<(String, String)>;

fn header<'a>(headers: &'a Headers, name: &str) -> Option<&'a str> {
    headers
        .iter()
        .find(|(key, _)| key == name)
        .map(|(_, value)| value.as_str())
}

fn fetch(url: &Url) -> Result<(u16, Headers, Vec<u8>)> {
    let mut stream = connect(&url.host, url.port, CONNECT_TIMEOUT)?;
    stream.set_read_timeout(Some(REQUEST_TIMEOUT))?;
    stream.set_write_timeout(Some(REQUEST_TIMEOUT))?;
    let request = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nUser-Agent: codecrafters-bittorrent-rust\r\nAccept: */*\r\nConnection: close\r\n\r\n",
        url.target, url.authority
    );
    stream.write_all(request.as_bytes())?;

    let mut reader = BufReader::new(stream);
    let (status, headers) = loop {
        let status_line = read_line(&mut reader)?.ok_or("tracker closed the connection without answering")?;
        let status: u16 = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|code| code.parse().ok())
            .ok_or_else(|| format!("bad HTTP status line from tracker: {status_line}"))?;
        let mut headers = Headers::new();
        while let Some(line) = read_line(&mut reader)? {
            if line.is_empty() {
                break;
            }
            if let Some((name, value)) = line.split_once(':') {
                headers.push((name.trim().to_ascii_lowercase(), value.trim().to_string()));
            }
        }
        // 1xx responses are interim; the real one follows.
        if !(100..200).contains(&status) {
            break (status, headers);
        }
    };

    let chunked = header(&headers, "transfer-encoding").is_some_and(|value| value.to_ascii_lowercase().contains("chunked"));
    let body = if status == 204 || status == 304 {
        Vec::new()
    } else if chunked {
        read_chunked(&mut reader)?
    } else if let Some(length) = header(&headers, "content-length") {
        let length: u64 = length
            .parse()
            .map_err(|_| format!("bad Content-Length from tracker: {length}"))?;
        let mut body = Vec::new();
        (&mut reader).take(length).read_to_end(&mut body)?;
        if (body.len() as u64) < length {
            return Err("tracker's response was cut short".into());
        }
        body
    } else {
        let mut body = Vec::new();
        reader.read_to_end(&mut body)?;
        body
    };
    Ok((status, headers, body))
}

fn read_chunked(reader: &mut BufReader<TcpStream>) -> Result<Vec<u8>> {
    let mut body = Vec::new();
    loop {
        let line = read_line(reader)?.ok_or("tracker's response was cut short")?;
        let size_text = line.split(';').next().unwrap_or_default().trim();
        let size = usize::from_str_radix(size_text, 16).map_err(|_| format!("bad chunk size from tracker: {line}"))?;
        if size == 0 {
            // Skip any trailers, up to the blank line that ends the response.
            while let Some(trailer) = read_line(reader)? {
                if trailer.is_empty() {
                    break;
                }
            }
            return Ok(body);
        }
        let start = body.len();
        body.resize(start + size, 0);
        reader.read_exact(&mut body[start..])?;
        read_line(reader)?; // the CRLF after each chunk
    }
}

/// Reads one line without its line ending, or None at end of stream.
fn read_line(reader: &mut BufReader<TcpStream>) -> Result<Option<String>> {
    let mut line = Vec::new();
    if reader.read_until(b'\n', &mut line)? == 0 {
        return Ok(None);
    }
    while matches!(line.last(), Some(b'\n' | b'\r')) {
        line.pop();
    }
    Ok(Some(String::from_utf8_lossy(&line).into_owned()))
}
