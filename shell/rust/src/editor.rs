//! A small stand-in for readline: typing, cursor keys, history and TAB completion.

use std::fs::File;
use std::io::{self, IsTerminal, Read, Write};
use std::mem::ManuallyDrop;
use std::os::fd::FromRawFd;
use std::process::{Command, Stdio};

use crate::Shell;
use crate::completer;

const CTRL_A: u8 = 1;
const CTRL_C: u8 = 3;
const CTRL_D: u8 = 4;
const CTRL_E: u8 = 5;
const BACKSPACE: u8 = 8;
const TAB: u8 = 9;
const NEWLINE: u8 = 10;
const RETURN: u8 = 13;
const CTRL_U: u8 = 21;
const ESCAPE: u8 = 27;
const DELETE: u8 = 127;

fn write(text: &str) {
    let mut stdout = io::stdout().lock();
    let _ = stdout.write_all(text.as_bytes());
    let _ = stdout.flush();
}

fn move_left(columns: usize) -> String {
    if columns == 0 { String::new() } else { format!("\x1b[{columns}D") }
}

/// Raw mode through stty, which works on whatever its stdin is. Only used when stdin is
/// a terminal; the editor itself runs either way.
struct Terminal {
    original: Option<String>,
}

impl Terminal {
    fn new() -> Self {
        let original = if io::stdin().is_terminal() { stty(&["-g"]) } else { None };
        Terminal { original }
    }

    fn enter_raw_mode(&self) {
        // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
        if self.original.is_some() {
            stty(&["-icanon", "-echo", "-isig", "min", "1", "time", "0"]);
        }
    }

    fn leave_raw_mode(&self) {
        if let Some(original) = &self.original {
            stty(&[original.as_str()]);
        }
    }
}

fn stty(args: &[&str]) -> Option<String> {
    let output = Command::new("stty").args(args).stdin(Stdio::inherit()).stderr(Stdio::null()).output().ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).trim().to_string())
}

pub struct LineEditor {
    terminal: Terminal,
    // Reads go straight to the descriptor, a byte at a time: std's buffered stdin could
    // swallow input meant for the program the user is about to run.
    input: ManuallyDrop<File>,
    prompt: String,
    line: Vec<char>,
    cursor: usize,
}

impl LineEditor {
    pub fn new() -> Self {
        // SAFETY: fd 0 stays open for the life of the process, and ManuallyDrop keeps
        // this File from ever closing it.
        let input = ManuallyDrop::new(unsafe { File::from_raw_fd(0) });
        LineEditor { terminal: Terminal::new(), input, prompt: String::new(), line: Vec::new(), cursor: 0 }
    }

    /// The next line, or `None` at end of input.
    pub fn read_line(&mut self, prompt: &str, shell: &Shell) -> Option<String> {
        // Go raw before showing the prompt, so nothing typed straight away gets echoed by
        // the terminal behind our back.
        self.terminal.enter_raw_mode();
        write(prompt);
        let line = self.edit(prompt, shell);
        self.terminal.leave_raw_mode();
        line
    }

    pub fn leave_raw_mode(&self) {
        self.terminal.leave_raw_mode();
    }

    fn read_byte(&mut self) -> Option<u8> {
        let mut byte = [0u8; 1];
        loop {
            match self.input.read(&mut byte) {
                Ok(1) => return Some(byte[0]),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                _ => return None,
            }
        }
    }

    fn text(&self) -> String {
        self.line.iter().collect()
    }

    fn edit(&mut self, prompt: &str, shell: &Shell) -> Option<String> {
        self.prompt = prompt.to_string();
        self.line.clear();
        self.cursor = 0;
        let entries = &shell.history.entries;
        let mut position = entries.len();
        let mut unfinished = String::new();
        let mut previous_was_tab = false;

        loop {
            let Some(key) = self.read_byte() else {
                return if self.line.is_empty() { None } else { Some(self.text()) };
            };
            match key {
                NEWLINE | RETURN => {
                    write("\n");
                    return Some(self.text());
                }
                TAB => self.complete(shell, previous_was_tab),
                BACKSPACE | DELETE => self.delete_before_cursor(),
                ESCAPE => {
                    if self.read_byte() == Some(b'[') {
                        match self.read_byte() {
                            Some(b'A') if position > 0 => {
                                if position == entries.len() {
                                    unfinished = self.text();
                                }
                                position -= 1;
                                self.replace_line(&entries[position]);
                            }
                            Some(b'B') if position < entries.len() => {
                                position += 1;
                                let text = if position == entries.len() { unfinished.clone() } else { entries[position].clone() };
                                self.replace_line(&text);
                            }
                            Some(b'C') => self.move_cursor((self.cursor + 1).min(self.line.len())),
                            Some(b'D') => self.move_cursor(self.cursor.saturating_sub(1)),
                            Some(b'H') => self.move_cursor(0),
                            Some(b'F') => self.move_cursor(self.line.len()),
                            Some(b'3') => {
                                self.read_byte(); // the ~ that ends the Delete key's sequence
                                self.delete_at_cursor();
                            }
                            _ => {}
                        }
                    }
                }
                CTRL_A => self.move_cursor(0),
                CTRL_E => self.move_cursor(self.line.len()),
                CTRL_U => {
                    self.line.drain(..self.cursor);
                    self.cursor = 0;
                    self.redraw();
                }
                CTRL_C => {
                    write(&format!("^C\n{prompt}"));
                    self.line.clear();
                    self.cursor = 0;
                    position = entries.len();
                    unfinished.clear();
                }
                CTRL_D => {
                    if self.line.is_empty() {
                        write("\n");
                        return None;
                    }
                    self.delete_at_cursor();
                }
                key if key >= 0x20 => {
                    let character = self.read_character(key);
                    self.insert(character);
                }
                _ => {}
            }
            previous_was_tab = key == TAB;
        }
    }

    /// Non-ASCII characters arrive as several bytes, and the first says how many follow.
    fn read_character(&mut self, first: u8) -> char {
        let extra = if first >= 0xF0 {
            3
        } else if first >= 0xE0 {
            2
        } else if first >= 0xC0 {
            1
        } else {
            0
        };
        let mut bytes = vec![first];
        for _ in 0..extra {
            bytes.extend(self.read_byte());
        }
        String::from_utf8_lossy(&bytes).chars().next().unwrap_or('\u{FFFD}')
    }

    fn complete(&mut self, shell: &Shell, second_tab_in_a_row: bool) {
        let completion = completer::complete(shell, &self.line, self.cursor);
        if let Some(replacement) = completion.replacement {
            let tail = self.line.split_off(self.cursor);
            self.line.truncate(completion.word_start);
            self.line.extend(replacement.chars());
            self.cursor = self.line.len();
            self.line.extend(tail);
            self.redraw();
        } else if second_tab_in_a_row && !completion.choices.is_empty() {
            write(&format!("\n{}\n", completion.choices.join("  ")));
            self.redraw();
        } else {
            write("\x07");
        }
    }

    fn insert(&mut self, character: char) {
        self.line.insert(self.cursor, character);
        self.cursor += 1;
        let rest: String = self.line[self.cursor..].iter().collect();
        write(&format!("{character}{rest}{}", move_left(self.line.len() - self.cursor)));
    }

    fn delete_before_cursor(&mut self) {
        if self.cursor == 0 {
            return;
        }
        self.cursor -= 1;
        self.line.remove(self.cursor);
        let rest: String = self.line[self.cursor..].iter().collect();
        write(&format!("\x08{rest} {}", move_left(self.line.len() - self.cursor + 1)));
    }

    fn delete_at_cursor(&mut self) {
        if self.cursor == self.line.len() {
            return;
        }
        self.line.remove(self.cursor);
        let rest: String = self.line[self.cursor..].iter().collect();
        write(&format!("{rest} {}", move_left(self.line.len() - self.cursor + 1)));
    }

    fn move_cursor(&mut self, position: usize) {
        if position < self.cursor {
            write(&move_left(self.cursor - position));
        } else if position > self.cursor {
            write(&format!("\x1b[{}C", position - self.cursor));
        }
        self.cursor = position;
    }

    fn replace_line(&mut self, text: &str) {
        self.line = text.chars().collect();
        self.cursor = self.line.len();
        self.redraw();
    }

    fn redraw(&self) {
        write(&format!("\r\x1b[K{}{}{}", self.prompt, self.text(), move_left(self.line.len() - self.cursor)));
    }
}
