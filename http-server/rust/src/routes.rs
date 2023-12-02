//! The endpoints:
//!   GET  /                  200, empty
//!   GET  /echo/{text}       the text back, as text/plain
//!   GET  /user-agent        the User-Agent header back
//!   GET  /files/{name}      a file from the --directory
//!   POST /files/{name}      saves the body as a file in the --directory
//! HEAD works wherever GET does.

use std::env;
use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Component, Path, PathBuf};

use crate::request::Request;
use crate::response::Response;

pub struct Routes {
    directory: Option<PathBuf>, // None when --directory wasn't given
}

impl Routes {
    pub fn new(directory: Option<PathBuf>) -> io::Result<Self> {
        // Joining onto the working directory leaves an absolute path as it is.
        let directory = directory
            .map(|dir| env::current_dir().map(|cwd| normalize(&cwd.join(dir))))
            .transpose()?;
        Ok(Routes { directory })
    }

    pub fn handle(&self, request: &Request) -> io::Result<Response> {
        let path = request.path();
        let method = if request.method == "HEAD" { "GET" } else { request.method.as_str() };

        if path == "/" {
            return Ok(if method == "GET" { Response::new(200) } else { not_allowed("GET, HEAD") });
        }
        if let Some(text) = path.strip_prefix("/echo/") {
            return Ok(if method == "GET" { Response::text(text) } else { not_allowed("GET, HEAD") });
        }
        if path == "/user-agent" {
            if method != "GET" {
                return Ok(not_allowed("GET, HEAD"));
            }
            return Ok(Response::text(request.header("User-Agent").unwrap_or("")));
        }
        if let (Some(name), Some(directory)) = (path.strip_prefix("/files/"), &self.directory) {
            return match method {
                "GET" => read_file(directory, name),
                "POST" => write_file(directory, name, &request.body),
                _ => Ok(not_allowed("GET, HEAD, POST")),
            };
        }
        Ok(Response::new(404))
    }

    /// Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
    /// A q of 0 means "not this one".
    pub fn accepts_gzip(request: &Request) -> bool {
        let Some(accepted) = request.header("Accept-Encoding") else {
            return false;
        };
        for entry in accepted.split(',') {
            let mut parts = entry.split(';');
            if parts.next().unwrap_or("").trim().to_lowercase() != "gzip" {
                continue;
            }
            for parameter in parts {
                let parameter = parameter.trim().to_lowercase();
                if let Some(q) = parameter.strip_prefix("q=") {
                    return q.parse::<f64>().is_ok_and(|q| q > 0.0);
                }
            }
            return true;
        }
        false
    }
}

fn read_file(directory: &Path, name: &str) -> io::Result<Response> {
    let Some(file) = resolve(directory, name).filter(|file| file.is_file()) else {
        return Ok(Response::new(404));
    };
    match fs::read(&file) {
        Ok(content) => Ok(Response::new(200).body("application/octet-stream", content)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(Response::new(404)), // deleted just now
        Err(e) => Err(e),
    }
}

fn write_file(directory: &Path, name: &str, content: &[u8]) -> io::Result<Response> {
    let Some(file) = resolve(directory, name).filter(|file| !file.is_dir()) else {
        return Ok(Response::new(403));
    };
    if let Some(parent) = file.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(&file, content)?;
    Ok(Response::new(201))
}

/// Maps a name from the URL to a file in the directory. Returns None for
/// names that would escape it, like "../../etc/passwd".
fn resolve(directory: &Path, name: &str) -> Option<PathBuf> {
    let decoded = percent_decode(name)?;
    if decoded.is_empty() || decoded.contains('\0') {
        return None;
    }
    let file = normalize(&directory.join(decoded));
    (file.starts_with(directory) && file != directory).then_some(file)
}

/// Resolves "." and ".." by looking at the path alone, without touching the disk,
/// like Java's Path.normalize. The paths here are absolute, so ".." at the root stays there.
fn normalize(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                if matches!(normalized.components().next_back(), Some(Component::Normal(_))) {
                    normalized.pop();
                }
            }
            other => normalized.push(other),
        }
    }
    normalized
}

/// Turns %2F and friends back into characters. Returns None if an escape is broken.
/// Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
fn percent_decode(text: &str) -> Option<String> {
    // The target was read as ISO-8859-1, so every char fits in a byte.
    let chars: Vec<char> = text.chars().collect();
    let mut out = Vec::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '%' {
            let high = chars.get(i + 1)?.to_digit(16)?;
            let low = chars.get(i + 2)?.to_digit(16)?;
            out.push((high << 4 | low) as u8);
            i += 3;
        } else {
            out.push(chars[i] as u8);
            i += 1;
        }
    }
    Some(String::from_utf8_lossy(&out).into_owned())
}

fn not_allowed(allowed: &str) -> Response {
    Response::new(405).header("Allow", allowed)
}
