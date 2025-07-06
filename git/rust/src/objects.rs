//! The .git directory, and the object database inside it. Every object is stored
//! as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".

use std::fs;
use std::io::{Read, Write};
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use flate2::Compression;
use flate2::read::ZlibDecoder;
use flate2::write::ZlibEncoder;
use sha1::{Digest, Sha1};

pub struct GitObject {
    pub kind: String,
    pub content: Vec<u8>,
}

pub struct Repository {
    pub git_dir: PathBuf,
}

impl Repository {
    pub fn new(work_tree: PathBuf) -> Self {
        Repository { git_dir: work_tree.join(".git") }
    }

    pub fn init(&self, branch: &str) -> Result<()> {
        fs::create_dir_all(self.git_dir.join("objects"))?;
        fs::create_dir_all(self.git_dir.join("refs").join("heads"))?;
        fs::create_dir_all(self.git_dir.join("refs").join("tags"))?;
        fs::write(self.git_dir.join("HEAD"), format!("ref: refs/heads/{branch}\n"))?;
        Ok(())
    }

    pub fn write(&self, kind: &str, content: &[u8]) -> Result<String> {
        let stored = with_header(kind, content);
        let hash = to_hex(&sha1(&stored));
        let path = self.object_path(&hash);
        if !path.exists() {
            let directory = path.parent().expect("object paths have a parent");
            fs::create_dir_all(directory)?;
            let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
            encoder.write_all(&stored)?;
            let compressed = encoder.finish()?;
            // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
            let temporary = directory.join(format!("tmp_obj_{}_{}", std::process::id(), &hash[2..]));
            fs::write(&temporary, compressed)?;
            fs::rename(&temporary, &path)?;
        }
        Ok(hash)
    }

    pub fn read(&self, hash: &str) -> Result<GitObject> {
        if hash.len() != 40 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            bail!("Not a valid object name {hash}");
        }
        let path = self.object_path(hash);
        if !path.exists() {
            bail!("Not a valid object name {hash}");
        }
        let compressed = fs::read(&path)?;
        let mut stored = Vec::new();
        ZlibDecoder::new(&compressed[..])
            .read_to_end(&mut stored)
            .context("object file is corrupt")?;
        let space = stored.iter().position(|&b| b == b' ').context("object header is corrupt")?;
        let nul = stored.iter().position(|&b| b == 0).context("object header is corrupt")?;
        if nul < space {
            bail!("object header is corrupt");
        }
        Ok(GitObject {
            kind: String::from_utf8_lossy(&stored[..space]).into_owned(),
            content: stored[nul + 1..].to_vec(),
        })
    }

    pub fn write_ref(&self, name: &str, hash: &str) -> Result<()> {
        let path = self.git_dir.join(name);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(path, format!("{hash}\n"))?;
        Ok(())
    }

    fn object_path(&self, hash: &str) -> PathBuf {
        // The first two hex digits become a directory, so no one directory ends up with millions of files.
        self.git_dir.join("objects").join(&hash[..2]).join(&hash[2..])
    }
}

/// The hash an object would get, without storing it.
pub fn hash(kind: &str, content: &[u8]) -> String {
    to_hex(&sha1(&with_header(kind, content)))
}

fn with_header(kind: &str, content: &[u8]) -> Vec<u8> {
    let mut stored = format!("{kind} {}\0", content.len()).into_bytes();
    stored.extend_from_slice(content);
    stored
}

pub fn sha1(data: &[u8]) -> [u8; 20] {
    let mut digest = [0u8; 20];
    digest.copy_from_slice(&Sha1::digest(data));
    digest
}

pub fn to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn from_hex(hex: &str) -> Result<Vec<u8>> {
    if hex.len() % 2 != 0 || !hex.is_ascii() {
        bail!("bad hash {hex}");
    }
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).with_context(|| format!("bad hash {hex}")))
        .collect()
}
