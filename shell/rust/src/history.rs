use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::Path;

/// Command history in memory, and syncing it with a file.
#[derive(Default)]
pub struct History {
    pub entries: Vec<String>,
    /// Entries before this index are already on disk, so `history -a` skips them.
    saved: usize,
}

impl History {
    pub fn add(&mut self, line: &str) {
        self.entries.push(line.to_string());
    }

    pub fn clear(&mut self) {
        self.entries.clear();
        self.saved = 0;
    }

    /// The most recent entries, numbered from 1 over the whole history.
    pub fn format(&self, limit: usize) -> String {
        let start = self.entries.len().saturating_sub(limit);
        self.entries[start..]
            .iter()
            .enumerate()
            .map(|(i, entry)| format!("{:>5}  {}\n", start + i + 1, entry))
            .collect()
    }

    pub fn read_from(&mut self, path: &Path) -> io::Result<()> {
        let text = fs::read_to_string(path)?;
        self.entries.extend(text.lines().filter(|line| !line.trim().is_empty()).map(str::to_string));
        Ok(())
    }

    pub fn write_to(&mut self, path: &Path) -> io::Result<()> {
        fs::write(path, lines(&self.entries))?;
        self.saved = self.entries.len();
        Ok(())
    }

    pub fn append_unsaved_to(&mut self, path: &Path) -> io::Result<()> {
        let mut file = OpenOptions::new().create(true).append(true).open(path)?;
        file.write_all(lines(&self.entries[self.saved..]).as_bytes())?;
        self.saved = self.entries.len();
        Ok(())
    }

    /// A missing HISTFILE just means starting with no history.
    pub fn load_at_startup(&mut self, path: &Path) {
        let _ = self.read_from(path);
        self.saved = self.entries.len();
    }
}

fn lines(entries: &[String]) -> String {
    entries.iter().map(|entry| format!("{entry}\n")).collect()
}
