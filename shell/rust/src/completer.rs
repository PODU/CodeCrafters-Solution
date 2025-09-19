//! Decides what pressing TAB should do. Showing the result is the line editor's job.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};

use crate::Shell;
use crate::builtins::{self, NAMES};

const CHARS_TO_ESCAPE: &str = " \t'\"\\$&|<>;()*?#`!";

/// `replacement` is the new text for `line[word_start..cursor]` (character indices).
/// Without one, `choices` lists what the user could pick from, empty when nothing matched.
pub struct Completion {
    pub word_start: usize,
    pub replacement: Option<String>,
    pub choices: Vec<String>,
}

/// Which word the cursor is on, read with the same quote and escape rules as the parser.
struct WordUnderCursor {
    earlier: Vec<String>,
    text: String,
    start: usize,
    after_redirection: bool,
}

impl WordUnderCursor {
    fn scan(before_cursor: &[char]) -> Self {
        let mut word = WordUnderCursor { earlier: Vec::new(), text: String::new(), start: 0, after_redirection: false };
        let mut current = String::new();
        let mut quote: Option<char> = None;
        let mut i = 0;
        while i < before_cursor.len() {
            let c = before_cursor[i];
            let next = before_cursor.get(i + 1).copied();
            match quote {
                Some('\'') => {
                    if c == '\'' {
                        quote = None;
                    } else {
                        current.push(c);
                    }
                }
                Some(_) => match next {
                    _ if c == '"' => quote = None,
                    Some(n) if c == '\\' && "\"\\$`".contains(n) => {
                        current.push(n);
                        i += 1;
                    }
                    _ => current.push(c),
                },
                None => match c {
                    '\'' | '"' => quote = Some(c),
                    '\\' if next.is_some() => {
                        current.extend(next);
                        i += 1;
                    }
                    '|' | '&' => {
                        word.finish(&mut current, i + 1);
                        word.earlier.clear(); // a new command starts here
                        word.after_redirection = false;
                    }
                    '>' => {
                        word.finish(&mut current, i + 1);
                        word.after_redirection = true;
                    }
                    c if c.is_whitespace() => word.finish(&mut current, i + 1),
                    c => current.push(c),
                },
            }
            i += 1;
        }
        word.text = current;
        word
    }

    fn finish(&mut self, current: &mut String, next_start: usize) {
        if !current.is_empty() {
            if !self.after_redirection {
                self.earlier.push(std::mem::take(current));
            }
            current.clear();
            self.after_redirection = false;
        }
        self.start = next_start;
    }

    fn in_command_position(&self) -> bool {
        self.earlier.is_empty() && !self.after_redirection
    }

    fn command(&self) -> &str {
        self.earlier.first().map_or("", String::as_str)
    }

    fn previous(&self) -> &str {
        self.earlier.last().map_or("", String::as_str)
    }
}

pub fn complete(shell: &Shell, line: &[char], cursor: usize) -> Completion {
    let word = WordUnderCursor::scan(&line[..cursor]);
    if word.in_command_position() && !word.text.contains('/') {
        let mut candidates = BTreeMap::new();
        for name in builtins::executables_starting_with(&word.text) {
            candidates.insert(name, false);
        }
        for name in NAMES.iter().filter(|name| name.starts_with(&word.text)) {
            candidates.insert(name.to_string(), false);
        }
        return choose(&word, "", &candidates, true);
    }
    let script = if word.after_redirection { None } else { shell.completion_scripts.get(word.command()) };
    if let Some(script) = script.filter(|_| !word.in_command_position()) {
        let candidates: BTreeMap<String, bool> = run_script(shell, script, &word, line, cursor)
            .into_iter()
            .filter(|candidate| !candidate.trim().is_empty())
            .map(|candidate| (candidate, false))
            .collect();
        // Scripts answer with exact text, so it goes in as is.
        return choose(&word, "", &candidates, false);
    }
    complete_filename(shell, &word)
}

fn complete_filename(shell: &Shell, word: &WordUnderCursor) -> Completion {
    let split = word.text.rfind('/').map_or(0, |slash| slash + 1);
    let (directory_part, prefix) = word.text.split_at(split);
    let directory = match (directory_part.strip_prefix("~/"), shell.variable("HOME")) {
        (Some(rest), Some(home)) => Path::new(&home).join(rest),
        _ => shell.resolve(if directory_part.is_empty() { "." } else { directory_part }),
    };
    let mut candidates = BTreeMap::new();
    if let Ok(entries) = fs::read_dir(&directory) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with(prefix) {
                candidates.insert(name, entry.path().is_dir());
            }
        }
    }
    choose(word, directory_part, &candidates, true)
}

fn run_script(shell: &Shell, script: &str, word: &WordUnderCursor, line: &[char], cursor: usize) -> Vec<String> {
    // bash's calling convention: the command, the word being completed and the word
    // before it. For `git <TAB>` the word before it is `git` itself.
    let comp_point: usize = line[..cursor].iter().map(|c| c.len_utf8()).sum();
    let output = Command::new(script)
        .args([word.command(), word.text.as_str(), word.previous()])
        .current_dir(&shell.cwd)
        .env("COMP_LINE", line.iter().collect::<String>())
        .env("COMP_POINT", comp_point.to_string())
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output();
    match output {
        Ok(output) => String::from_utf8_lossy(&output.stdout).lines().map(str::to_string).collect(),
        Err(_) => Vec::new(), // a broken script is the same as having no suggestions
    }
}

/// One match is completed in full, several are completed as far as they agree, and
/// otherwise the user has a choice to make. `candidates` maps name to "is a directory".
fn choose(word: &WordUnderCursor, directory_part: &str, candidates: &BTreeMap<String, bool>, escape: bool) -> Completion {
    let start = word.start;
    let none = |choices| Completion { word_start: start, replacement: None, choices };
    let (Some((first, _)), Some((last, _))) = (candidates.first_key_value(), candidates.last_key_value()) else {
        return none(Vec::new());
    };
    if candidates.len() == 1 {
        let ending = if candidates[first] { "/" } else { " " };
        let replacement = render(&format!("{directory_part}{first}"), escape) + ending;
        return Completion { word_start: start, replacement: Some(replacement), choices: Vec::new() };
    }
    let typed = &word.text[directory_part.len()..];
    // In sorted order the first and last names differ the most, so what they share,
    // everything in between shares too.
    let common: String = first.chars().zip(last.chars()).take_while(|(a, b)| a == b).map(|(a, _)| a).collect();
    if common.chars().count() > typed.chars().count() && common.starts_with(typed) {
        let replacement = render(&format!("{directory_part}{common}"), escape);
        return Completion { word_start: start, replacement: Some(replacement), choices: Vec::new() };
    }
    none(candidates.iter().map(|(name, &is_dir)| if is_dir { format!("{name}/") } else { name.clone() }).collect())
}

fn render(text: &str, escape: bool) -> String {
    if !escape {
        return text.to_string();
    }
    let mut escaped = String::with_capacity(text.len());
    for c in text.chars() {
        if CHARS_TO_ESCAPE.contains(c) {
            escaped.push('\\');
        }
        escaped.push(c);
    }
    escaped
}
