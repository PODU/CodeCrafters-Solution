//! Runs a compiled pattern over stdin or files and prints what grep would.

use std::fs;
use std::io::{self, BufWriter, IsTerminal, Read, Write};
use std::path::Path;

use crate::regex::Regex;

const HIGHLIGHT_START: &str = "\x1b[01;31m";
const HIGHLIGHT_END: &str = "\x1b[m";

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Color {
    Always,
    Never,
    Auto,
}

pub struct Options {
    pub only_matching: bool,
    pub recursive: bool,
    pub color: Color,
}

pub struct Grep {
    regex: Regex,
    options: Options,
    highlight: bool,
    out: BufWriter<io::Stdout>,
    matched: bool,
    failed: bool,
}

impl Grep {
    pub fn new(regex: Regex, options: Options) -> Grep {
        let highlight = match options.color {
            Color::Always => true,
            Color::Never => false,
            Color::Auto => io::stdout().is_terminal(),
        };
        Grep {
            regex,
            options,
            highlight,
            out: BufWriter::new(io::stdout()),
            matched: false,
            failed: false,
        }
    }

    /// Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong.
    pub fn run(mut self, files: &[String]) -> i32 {
        if files.is_empty() && self.options.recursive {
            self.search_tree(".", true);
        } else if files.is_empty() {
            let mut bytes = Vec::new();
            match io::stdin().read_to_end(&mut bytes) {
                Ok(_) => self.search(&String::from_utf8_lossy(&bytes), None),
                Err(e) => self.error(&format!("(standard input): {e}")),
            }
        } else {
            let show_names = files.len() > 1;
            for file in files {
                if Path::new(file).is_dir() {
                    if self.options.recursive {
                        self.search_tree(file, false);
                    } else {
                        self.error(&format!("{file}: Is a directory"));
                    }
                } else {
                    self.search_file(Path::new(file), file, show_names);
                }
            }
        }

        let _ = self.out.flush();
        if self.failed {
            2
        } else if self.matched {
            0
        } else {
            1
        }
    }

    /// With -r, every match gets its file's path in front, even if only one file turns up.
    fn search_tree(&mut self, root: &str, from_cwd: bool) {
        // Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
        // A trailing slash on the directory is dropped, so dir/ gives dir/fruits.txt.
        let mut name = root;
        while name.len() > 1 && name.ends_with('/') {
            name = &name[..name.len() - 1];
        }
        let prefix = if from_cwd {
            String::new()
        } else {
            format!("{name}/")
        };
        self.walk(Path::new(root), &prefix, name);
    }

    /// Depth first, in name order, building names with "/" so they look the same everywhere.
    fn walk(&mut self, directory: &Path, prefix: &str, display: &str) {
        let mut entries = match fs::read_dir(directory) {
            Ok(listing) => listing.filter_map(Result::ok).collect::<Vec<_>>(),
            Err(e) => {
                self.error(&format!("{display}: {e}"));
                return;
            }
        };
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            let path = entry.path();
            let name = format!("{prefix}{}", entry.file_name().to_string_lossy());
            if path.is_dir() {
                self.walk(&path, &format!("{name}/"), &name);
            } else if path.is_file() {
                self.search_file(&path, &name, true);
            }
        }
    }

    fn search_file(&mut self, path: &Path, name: &str, show_name: bool) {
        match fs::read(path) {
            Ok(bytes) => self.search(&String::from_utf8_lossy(&bytes), show_name.then_some(name)),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                self.error(&format!("{name}: No such file or directory"));
            }
            Err(e) => self.error(&format!("{name}: {e}")),
        }
    }

    fn search(&mut self, content: &str, file_name: Option<&str>) {
        let prefix = file_name.map(|name| format!("{name}:")).unwrap_or_default();
        for line in split_lines(content) {
            let chars: Vec<char> = line.chars().collect();
            if self.regex.find(&chars, 0).is_none() {
                continue;
            }
            self.matched = true;

            let mut output = String::new();
            if self.options.only_matching {
                for (start, end) in self.matches_in(&chars) {
                    output.push_str(&prefix);
                    output.push_str(&self.paint(&chars[start..end]));
                    output.push('\n');
                }
            } else if self.highlight {
                output.push_str(&prefix);
                output.push_str(&self.highlight_matches(&chars));
                output.push('\n');
            } else {
                output.push_str(&prefix);
                output.push_str(line);
                output.push('\n');
            }
            let _ = self.out.write_all(output.as_bytes());
        }
    }

    /// Every non-overlapping match in the line, left to right. Empty matches are
    /// skipped over, since there's nothing in them to print or colour.
    fn matches_in(&self, line: &[char]) -> Vec<(usize, usize)> {
        let mut matches = Vec::new();
        let mut from = 0;
        while from <= line.len() {
            let Some((start, end)) = self.regex.find(line, from) else {
                break;
            };
            if start == end {
                from = start + 1;
            } else {
                matches.push((start, end));
                from = end;
            }
        }
        matches
    }

    fn highlight_matches(&self, line: &[char]) -> String {
        let mut result = String::new();
        let mut written = 0;
        for (start, end) in self.matches_in(line) {
            result.extend(&line[written..start]);
            result.push_str(&self.paint(&line[start..end]));
            written = end;
        }
        result.extend(&line[written..]);
        result
    }

    fn paint(&self, text: &[char]) -> String {
        let text: String = text.iter().collect();
        if self.highlight {
            format!("{HIGHLIGHT_START}{text}{HIGHLIGHT_END}")
        } else {
            text
        }
    }

    fn error(&mut self, message: &str) {
        let _ = self.out.flush();
        eprintln!("grep: {message}");
        self.failed = true;
    }
}

/// Lines split on \n. A newline at the very end finishes the last line rather than starting a new one.
fn split_lines(content: &str) -> Vec<&str> {
    // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
    if content.is_empty() {
        return vec![""];
    }
    content.strip_suffix('\n').unwrap_or(content).split('\n').collect()
}
