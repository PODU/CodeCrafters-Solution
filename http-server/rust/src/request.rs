use std::collections::HashMap;
use std::io::{self, BufRead, ErrorKind, Read};

const MAX_LINE: usize = 8 * 1024;
const MAX_HEADERS: usize = 100;
const MAX_BODY: usize = 16 * 1024 * 1024;

pub enum ReadError {
    /// The request was malformed. The status is the error to answer with, usually 400.
    Bad(u16),
    /// The connection failed or timed out, so there's nobody to answer.
    Io(io::Error),
}

impl From<io::Error> for ReadError {
    fn from(e: io::Error) -> Self {
        ReadError::Io(e)
    }
}

/// One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive.
pub struct Request {
    pub method: String,
    pub target: String,
    pub version: String,
    headers: HashMap<String, String>,
    pub body: Vec<u8>,
}

impl Request {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(&name.to_lowercase()).map(String::as_str)
    }

    /// The path part of the target, without any "?query".
    pub fn path(&self) -> &str {
        match self.target.find('?') {
            Some(question) => &self.target[..question],
            None => &self.target,
        }
    }

    /// Should the connection stay open after this request? HTTP/1.1 keeps it
    /// open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
    pub fn keep_alive(&self) -> bool {
        let tokens = self.header("Connection").unwrap_or("").to_lowercase();
        if self.version == "HTTP/1.0" {
            return tokens.contains("keep-alive");
        }
        !tokens.contains("close")
    }

    /// Reads the next request, or returns None if the client closed the connection cleanly between requests.
    pub fn read(input: &mut impl BufRead) -> Result<Option<Request>, ReadError> {
        let mut request_line = read_line(input)?;
        // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
        while request_line.as_deref() == Some("") {
            request_line = read_line(input)?;
        }
        let Some(request_line) = request_line else {
            return Ok(None);
        };

        let mut parts: Vec<&str> = request_line.split(' ').collect();
        // Trailing empty parts are dropped, so "GET / HTTP/1.1 " still counts as three parts.
        while parts.last() == Some(&"") {
            parts.pop();
        }
        if parts.len() != 3 || parts[0].is_empty() || parts[1].is_empty() {
            return Err(ReadError::Bad(400));
        }
        let version = parts[2];
        if version != "HTTP/1.1" && version != "HTTP/1.0" {
            return Err(ReadError::Bad(505));
        }

        let mut headers: HashMap<String, String> = HashMap::new();
        loop {
            // A connection closed in the middle of the headers is a bad request.
            let line = read_line(input)?.ok_or(ReadError::Bad(400))?;
            if line.is_empty() {
                break;
            }
            if headers.len() >= MAX_HEADERS {
                return Err(ReadError::Bad(431));
            }
            let colon = match line.find(':') {
                Some(colon) if colon > 0 => colon,
                _ => return Err(ReadError::Bad(400)),
            };
            let name = line[..colon].trim().to_lowercase();
            let value = line[colon + 1..].trim();
            // A repeated header is the same as one header with the values joined by commas.
            headers
                .entry(name)
                .and_modify(|first| {
                    first.push_str(", ");
                    first.push_str(value);
                })
                .or_insert_with(|| value.to_string());
        }

        let body = read_body(input, &headers)?;
        Ok(Some(Request {
            method: parts[0].to_string(),
            target: parts[1].to_string(),
            version: version.to_string(),
            headers,
            body,
        }))
    }
}

fn read_body(input: &mut impl BufRead, headers: &HashMap<String, String>) -> Result<Vec<u8>, ReadError> {
    if let Some(transfer_encoding) = headers.get("transfer-encoding") {
        if !transfer_encoding.eq_ignore_ascii_case("chunked") {
            return Err(ReadError::Bad(501));
        }
        return read_chunked(input);
    }

    let Some(content_length) = headers.get("content-length") else {
        return Ok(Vec::new());
    };
    let length: i64 = content_length.parse().map_err(|_| ReadError::Bad(400))?;
    if length < 0 {
        return Err(ReadError::Bad(400));
    }
    if length > MAX_BODY as i64 {
        return Err(ReadError::Bad(413));
    }
    let mut body = Vec::new();
    input.by_ref().take(length as u64).read_to_end(&mut body)?;
    if body.len() < length as usize {
        return Err(ReadError::Bad(400)); // the connection closed before the whole body arrived
    }
    Ok(body)
}

/// Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0.
fn read_chunked(input: &mut impl BufRead) -> Result<Vec<u8>, ReadError> {
    let mut body = Vec::new();
    loop {
        let size_line = read_line(input)?.ok_or(ReadError::Bad(400))?;
        // Chunk extensions can follow the size; they're ignored.
        let hex = size_line.split(';').next().unwrap_or("").trim();
        let size = i32::from_str_radix(hex, 16).map_err(|_| ReadError::Bad(400))?;
        if size < 0 || (body.len() + size as usize) > MAX_BODY {
            return Err(ReadError::Bad(413));
        }
        if size == 0 {
            // Optional trailer headers follow the last chunk, up to a blank line.
            while let Some(trailer) = read_line(input)? {
                if trailer.is_empty() {
                    break;
                }
            }
            return Ok(body);
        }
        let before = body.len();
        input.by_ref().take(size as u64).read_to_end(&mut body)?;
        if body.len() - before < size as usize {
            return Err(ReadError::Bad(400)); // the connection closed in the middle of a chunk
        }
        read_line(input)?; // the CRLF after each chunk's data
    }
}

/// Reads one line, without its line ending. Lines should end in CRLF, but a bare
/// LF is accepted too. Returns None at the end of the stream if nothing was read.
fn read_line(input: &mut impl BufRead) -> Result<Option<String>, ReadError> {
    let mut line = Vec::new();
    loop {
        let mut byte = [0u8; 1];
        match input.read_exact(&mut byte) {
            Ok(()) => {}
            Err(e) if e.kind() == ErrorKind::UnexpectedEof => {
                if line.is_empty() {
                    return Ok(None);
                }
                return Err(ReadError::Bad(400)); // the connection closed in the middle of a line
            }
            Err(e) => return Err(e.into()),
        }
        if byte[0] == b'\n' {
            break;
        }
        line.push(byte[0]);
        if line.len() > MAX_LINE {
            return Err(ReadError::Bad(431));
        }
    }
    if line.last() == Some(&b'\r') {
        line.pop();
    }
    // ISO-8859-1: every byte maps to the char with the same number, so nothing is lost.
    Ok(Some(line.into_iter().map(char::from).collect()))
}
