//! Tree objects: a directory listing of names, modes and the hashes of what they point to.

use std::fs;
use std::path::Path;

use anyhow::{Context, Result, bail};

use crate::index;
use crate::objects::{self, Repository};

pub const DIRECTORY: &str = "40000";
pub const FILE: &str = "100644";
pub const EXECUTABLE: &str = "100755";
pub const SYMLINK: &str = "120000";
pub const SUBMODULE: &str = "160000";

pub struct Entry {
    pub mode: String,
    pub name: String,
    pub hash: String,
}

impl Entry {
    pub fn is_tree(&self) -> bool {
        self.mode == DIRECTORY
    }

    /// Git sorts by name, but compares a directory as if its name ended in "/".
    /// So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
    fn sort_key(&self) -> Vec<u8> {
        let mut key = self.name.as_bytes().to_vec();
        if self.is_tree() {
            key.push(b'/');
        }
        key
    }
}

/// Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators.
pub fn parse(content: &[u8]) -> Result<Vec<Entry>> {
    let mut entries = Vec::new();
    let mut position = 0;
    while position < content.len() {
        let rest = &content[position..];
        let space = rest.iter().position(|&b| b == b' ').context("tree object is corrupt")?;
        let nul = rest.iter().position(|&b| b == 0).context("tree object is corrupt")?;
        if nul < space || nul + 21 > rest.len() {
            bail!("tree object is corrupt");
        }
        entries.push(Entry {
            mode: String::from_utf8_lossy(&rest[..space]).into_owned(),
            name: String::from_utf8_lossy(&rest[space + 1..nul]).into_owned(),
            hash: objects::to_hex(&rest[nul + 1..nul + 21]),
        });
        position += nul + 21;
    }
    Ok(entries)
}

/// Snapshots a directory as a tree, writing blobs and subtrees as it goes.
/// Returns None for a directory with nothing to store: Git can't record empty directories.
pub fn write_tree(repository: &Repository, directory: &Path) -> Result<Option<String>> {
    let mut entries = Vec::new();
    for child in fs::read_dir(directory)? {
        let child = child?;
        let name = child.file_name().to_string_lossy().into_owned();
        if name == ".git" {
            continue;
        }
        let path = child.path();
        let file_type = child.file_type()?; // does not follow symlinks
        if file_type.is_symlink() {
            let target = fs::read_link(&path)?;
            let hash = repository.write("blob", target.to_string_lossy().as_bytes())?;
            entries.push(Entry { mode: SYMLINK.to_string(), name, hash });
        } else if file_type.is_dir() {
            if let Some(hash) = write_tree(repository, &path)? {
                entries.push(Entry { mode: DIRECTORY.to_string(), name, hash });
            }
        } else {
            let mode = if is_executable(&child.metadata()?) { EXECUTABLE } else { FILE };
            let content = fs::read(&path).with_context(|| format!("couldn't read {}", path.display()))?;
            let hash = repository.write("blob", &content)?;
            entries.push(Entry { mode: mode.to_string(), name, hash });
        }
    }
    if entries.is_empty() {
        return Ok(None);
    }
    Ok(Some(repository.write("tree", &serialize(entries)?)?))
}

/// Only trusts the execute bit where the file system really has one, like git on Windows.
#[cfg(unix)]
fn is_executable(metadata: &fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    metadata.permissions().mode() & 0o100 != 0
}

#[cfg(not(unix))]
fn is_executable(_metadata: &fs::Metadata) -> bool {
    false
}

fn serialize(mut entries: Vec<Entry>) -> Result<Vec<u8>> {
    entries.sort_by_key(Entry::sort_key);
    let mut out = Vec::new();
    for entry in &entries {
        out.extend_from_slice(entry.mode.as_bytes());
        out.push(b' ');
        out.extend_from_slice(entry.name.as_bytes());
        out.push(0);
        out.extend_from_slice(&objects::from_hex(&entry.hash)?);
    }
    Ok(out)
}

/// Recreates a tree's files under a directory, and records each one for the
/// index. Used by clone to check out the work tree.
pub fn checkout(
    repository: &Repository,
    tree_hash: &str,
    directory: &Path,
    prefix: &str,
    checked_out: &mut Vec<index::Entry>,
) -> Result<()> {
    fs::create_dir_all(directory)?;
    for entry in parse(&repository.read(tree_hash)?.content)? {
        let target = directory.join(&entry.name);
        let path = format!("{prefix}{}", entry.name);
        let mode = entry.mode.clone();
        match mode.as_str() {
            DIRECTORY => checkout(repository, &entry.hash, &target, &format!("{path}/"), checked_out)?,
            SYMLINK => {
                let link = repository.read(&entry.hash)?.content;
                make_symlink(&link, &target)?;
                let size = link.len() as u64;
                checked_out.push(index::Entry { path, mode: entry.mode, hash: entry.hash, size });
            }
            SUBMODULE => {
                fs::create_dir_all(&target)?; // a submodule: just leave an empty directory
                checked_out.push(index::Entry { path, mode: entry.mode, hash: entry.hash, size: 0 });
            }
            _ => {
                let content = repository.read(&entry.hash)?.content;
                fs::write(&target, &content)?;
                if entry.mode == EXECUTABLE {
                    make_executable(&target)?;
                }
                let size = content.len() as u64;
                checked_out.push(index::Entry { path, mode: entry.mode, hash: entry.hash, size });
            }
        }
    }
    Ok(())
}

#[cfg(unix)]
fn make_symlink(link: &[u8], target: &Path) -> Result<()> {
    use std::os::unix::ffi::OsStrExt;
    std::os::unix::fs::symlink(std::ffi::OsStr::from_bytes(link), target)?;
    Ok(())
}

#[cfg(not(unix))]
fn make_symlink(link: &[u8], target: &Path) -> Result<()> {
    // Without symlinks, store the link target as a plain file, as git does with core.symlinks=false.
    fs::write(target, link)?;
    Ok(())
}

#[cfg(unix)]
fn make_executable(target: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let mut permissions = fs::metadata(target)?.permissions();
    permissions.set_mode(permissions.mode() | 0o111);
    fs::set_permissions(target, permissions)?;
    Ok(())
}

#[cfg(not(unix))]
fn make_executable(_target: &Path) -> Result<()> {
    Ok(())
}
