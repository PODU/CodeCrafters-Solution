//! The append-only file: every write, in the same format clients send it, so it
//! can be replayed after a restart. A manifest next to it says which file is the
//! one currently being written to.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use crate::config::Config;
use crate::reader::RespReader;
use crate::resp;

pub struct Aof {
    file: File,
    sync_every_write: bool,
}

impl Aof {
    /// Sets up the directory, manifest and file if they're missing. Returns the
    /// AOF ready for appending, plus the commands already in it, to be replayed.
    pub fn open(config: &Config) -> io::Result<(Aof, Vec<Vec<Vec<u8>>>)> {
        let directory = Path::new(&config.value("dir")).join(config.value("appenddirname"));
        let base_name = config.value("appendfilename");
        let manifest = directory.join(format!("{}.manifest", base_name));

        let file_name = if manifest.exists() {
            incremental_file_in(&manifest, &base_name)?
        } else {
            fs::create_dir_all(&directory)?;
            let name = format!("{}.1.incr.aof", base_name);
            fs::write(directory.join(&name), b"")?;
            fs::write(&manifest, format!("file {} seq 1 type i\n", name))?;
            name
        };

        let path: PathBuf = directory.join(&file_name);
        let commands = if path.exists() { read_commands(&path) } else { Vec::new() };
        let file = OpenOptions::new().create(true).append(true).open(&path)?;
        let sync_every_write = config.value("appendfsync").eq_ignore_ascii_case("always");
        Ok((Aof { file, sync_every_write }, commands))
    }

    pub fn append(&mut self, command: &[Vec<u8>]) {
        let encoded = resp::bulk_array(command);
        if let Err(e) = self.file.write_all(&encoded) {
            println!("Couldn't write to the append-only file: {}", e);
            return;
        }
        if self.sync_every_write {
            // "always" means it must be on disk before the client hears back.
            if let Err(e) = self.file.sync_data() {
                println!("Couldn't sync the append-only file: {}", e);
            }
        }
    }
}

/// Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i
fn incremental_file_in(manifest: &Path, base_name: &str) -> io::Result<String> {
    let text = fs::read(manifest)?;
    let text = String::from_utf8_lossy(&text);
    let mut found: Option<String> = None;
    for line in text.lines() {
        let words: Vec<&str> = line.split_whitespace().collect();
        let mut name: Option<&str> = None;
        let mut kind: Option<&str> = None;
        let mut i = 0;
        while i + 1 < words.len() {
            if words[i] == "file" {
                name = Some(words[i + 1]);
            } else if words[i] == "type" {
                kind = Some(words[i + 1]);
            }
            i += 2;
        }
        if let (Some("i"), Some(n)) = (kind, name) {
            found = Some(n.to_string()); // if there are several, the last one is the newest
        }
    }
    Ok(found.unwrap_or_else(|| format!("{}.1.incr.aof", base_name)))
}

/// Every complete command in the file. A crash can leave half a command at the
/// end; everything before it still counts.
fn read_commands(path: &Path) -> Vec<Vec<Vec<u8>>> {
    let mut commands = Vec::new();
    let file = match File::open(path) {
        Ok(f) => f,
        Err(_) => return commands,
    };
    let mut reader = RespReader::new(file);
    while let Ok(Some(command)) = reader.read_command() {
        if !command.is_empty() {
            commands.push(command);
        }
    }
    commands
}
