//! Writes .git/index, the staging area, after a checkout. Without it, real git
//! thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).

use std::fs;

use anyhow::{Context, Result};

use crate::objects::{self, Repository};

pub struct Entry {
    pub path: String,
    pub mode: String,
    pub hash: String,
    pub size: u64,
}

pub fn write(repository: &Repository, mut entries: Vec<Entry>) -> Result<()> {
    entries.sort_by(|a, b| a.path.as_bytes().cmp(b.path.as_bytes()));

    let mut out = Vec::new();
    out.extend_from_slice(b"DIRC");
    out.extend_from_slice(&2u32.to_be_bytes());
    out.extend_from_slice(&(entries.len() as u32).to_be_bytes());

    for entry in &entries {
        let name = entry.path.as_bytes();
        let mode = u32::from_str_radix(&entry.mode, 8).with_context(|| format!("bad mode {}", entry.mode))?;
        // ctime, mtime, device, inode, owner and group are left at zero. Git sees
        // the stat data doesn't match, checks the contents instead, and fills it in.
        out.extend_from_slice(&[0u8; 24]);
        out.extend_from_slice(&mode.to_be_bytes());
        out.extend_from_slice(&0u32.to_be_bytes()); // uid
        out.extend_from_slice(&0u32.to_be_bytes()); // gid
        out.extend_from_slice(&(entry.size as u32).to_be_bytes());
        out.extend_from_slice(&objects::from_hex(&entry.hash)?);
        out.extend_from_slice(&(name.len().min(0xFFF) as u16).to_be_bytes());
        out.extend_from_slice(name);
        // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
        let padding = 8 - ((62 + name.len()) % 8);
        out.resize(out.len() + padding, 0);
    }

    let checksum = objects::sha1(&out); // the file ends with a checksum of everything before it
    out.extend_from_slice(&checksum);
    fs::write(repository.git_dir.join("index"), out)?;
    Ok(())
}
