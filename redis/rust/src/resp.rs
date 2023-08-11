//! Builds replies in the Redis wire format. Everything is raw bytes, so any
//! value a client sends comes back out exactly as it went in.

pub fn ok() -> Vec<u8> {
    b"+OK\r\n".to_vec()
}

pub fn null_bulk() -> Vec<u8> {
    b"$-1\r\n".to_vec()
}

pub fn null_array() -> Vec<u8> {
    b"*-1\r\n".to_vec()
}

pub fn empty_array() -> Vec<u8> {
    b"*0\r\n".to_vec()
}

pub fn simple(text: &str) -> Vec<u8> {
    format!("+{}\r\n", text).into_bytes()
}

pub fn error(message: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(message.len() + 3);
    out.push(b'-');
    out.extend_from_slice(message);
    out.extend_from_slice(b"\r\n");
    out
}

pub fn error_str(message: &str) -> Vec<u8> {
    error(message.as_bytes())
}

pub fn integer(value: i64) -> Vec<u8> {
    format!(":{}\r\n", value).into_bytes()
}

pub fn bulk(data: &[u8]) -> Vec<u8> {
    let mut out = format!("${}\r\n", data.len()).into_bytes();
    out.extend_from_slice(data);
    out.extend_from_slice(b"\r\n");
    out
}

/// A bulk string, or the null bulk string for `None`.
pub fn bulk_opt(data: Option<&[u8]>) -> Vec<u8> {
    match data {
        Some(d) => bulk(d),
        None => null_bulk(),
    }
}

pub fn array(items: Vec<Vec<u8>>) -> Vec<u8> {
    let mut out = format!("*{}\r\n", items.len()).into_bytes();
    for item in items {
        out.extend_from_slice(&item);
    }
    out
}

/// An array of bulk strings. That's also exactly how a command looks on the wire.
pub fn bulk_array<T: AsRef<[u8]>>(items: &[T]) -> Vec<u8> {
    let mut out = format!("*{}\r\n", items.len()).into_bytes();
    for item in items {
        out.extend_from_slice(&bulk(item.as_ref()));
    }
    out
}

pub fn concat(parts: Vec<Vec<u8>>) -> Vec<u8> {
    parts.concat()
}

pub fn is_error(reply: &[u8]) -> bool {
    reply.first() == Some(&b'-')
}
