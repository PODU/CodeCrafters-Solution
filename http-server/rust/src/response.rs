use std::io::{self, Write};

use flate2::Compression;
use flate2::write::GzEncoder;

/// An HTTP response, built up and then written out in one go.
pub struct Response {
    status: u16,
    headers: Vec<(&'static str, String)>,
    body: Vec<u8>,
}

impl Response {
    pub fn new(status: u16) -> Self {
        Response { status, headers: Vec::new(), body: Vec::new() }
    }

    /// text comes from the request, which is read as ISO-8859-1 (one char per byte), so
    /// turning each char back into its byte sends exactly what the client sent.
    /// as_bytes() would give UTF-8, turning each non-ASCII byte into two.
    pub fn text(text: &str) -> Self {
        Response::new(200).body("text/plain", text.chars().map(|c| c as u8).collect())
    }

    /// Sets a header, replacing any earlier value but keeping its place in the order.
    pub fn header(mut self, name: &'static str, value: &str) -> Self {
        match self.headers.iter_mut().find(|(existing, _)| *existing == name) {
            Some((_, existing)) => *existing = value.to_string(),
            None => self.headers.push((name, value.to_string())),
        }
        self
    }

    pub fn body(self, content_type: &str, content: Vec<u8>) -> Self {
        let mut response = self.header("Content-Type", content_type);
        response.body = content;
        response
    }

    /// Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size.
    pub fn gzip(mut self) -> io::Result<Self> {
        let mut gzip = GzEncoder::new(Vec::new(), Compression::default());
        gzip.write_all(&self.body)?;
        self.body = gzip.finish()?;
        Ok(self.header("Content-Encoding", "gzip"))
    }

    pub fn has_body(&self) -> bool {
        !self.body.is_empty()
    }

    /// A response to HEAD gets the same headers as GET would, but no body.
    pub fn write_to(&self, out: &mut impl Write, include_body: bool) -> io::Result<()> {
        let mut head = format!("HTTP/1.1 {} {}\r\n", self.status, reason(self.status));
        for (name, value) in &self.headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        // Content-Length is always sent, even when it's 0. Without it, a client on a
        // kept-alive connection can't tell where this response ends and the next begins.
        head.push_str(&format!("Content-Length: {}\r\n\r\n", self.body.len()));
        out.write_all(head.as_bytes())?;
        if include_body {
            out.write_all(&self.body)?;
        }
        out.flush()
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        201 => "Created",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Content Too Large",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        505 => "HTTP Version Not Supported",
        _ => "Unknown",
    }
}
