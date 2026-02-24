//! Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
//! flat map of strings, which is all skill metadata needs. It understands:
//!   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
//!   key: |                   key: >                       plain values that wrap
//!     literal lines            folded lines                 onto indented lines
//! Nested maps and lists are kept as their raw text.

use std::collections::HashMap;

use crate::text;

#[derive(Debug, Clone, Default)]
pub struct Frontmatter {
    pub fields: HashMap<String, String>,
    pub body: String,
}

impl Frontmatter {
    pub fn parse(source: &str) -> Frontmatter {
        let mut normalized = source.replace("\r\n", "\n");
        if normalized.starts_with('\u{FEFF}') {
            normalized.remove(0);
        }
        let lines = text::lines(&normalized);
        if lines.first().is_none_or(|first| text::strip(first) != "---") {
            // no frontmatter: it's all body
            return Frontmatter {
                fields: HashMap::new(),
                body: text::strip(&normalized).to_string(),
            };
        }
        let Some(end) = (1..lines.len()).find(|&i| text::strip(lines[i]) == "---") else {
            return Frontmatter {
                fields: HashMap::new(),
                body: text::strip(&normalized).to_string(),
            };
        };
        let body = text::strip(&lines[end + 1..].join("\n")).to_string();
        Frontmatter {
            fields: parse_yaml(&lines[1..end]),
            body,
        }
    }
}

fn parse_yaml(lines: &[&str]) -> HashMap<String, String> {
    let mut fields = HashMap::new();
    let mut i = 0;
    while i < lines.len() {
        let line = lines[i];
        if text::is_blank(line)
            || text::strip_leading(line).starts_with('#')
            || text::starts_with_whitespace(line)
        {
            i += 1; // blank, a comment, or stray indentation that belongs to nothing
            continue;
        }
        let colon = match line.find(':') {
            Some(colon) if colon > 0 => colon,
            _ => {
                i += 1;
                continue;
            }
        };
        let key = text::strip(&line[..colon]).to_string();
        let value = text::strip(&line[colon + 1..]);
        i += 1;

        let start = i;
        while i < lines.len() && (text::is_blank(lines[i]) || text::starts_with_whitespace(lines[i])) {
            i += 1;
        }
        let continuation = &lines[start..i];

        let parsed = if value.starts_with('|') || value.starts_with('>') {
            block_scalar(value.starts_with('|'), continuation)
        } else if value.starts_with('"') {
            double_quoted(&join_folded(value, continuation))
        } else if value.starts_with('\'') {
            single_quoted(&join_folded(value, continuation))
        } else {
            strip_comment(&join_folded(value, continuation))
        };
        fields.insert(key, parsed);
    }
    fields
}

/// Plain and quoted values can wrap; the line breaks fold into single spaces.
fn join_folded(first: &str, continuation: &[&str]) -> String {
    let mut value = first.to_string();
    for line in continuation {
        if !text::is_blank(line) {
            if !value.is_empty() {
                value.push(' ');
            }
            value.push_str(text::strip(line));
        }
    }
    value
}

/// "|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed.
fn block_scalar(literal: bool, lines: &[&str]) -> String {
    let indent = lines
        .iter()
        .filter(|line| !text::is_blank(line))
        .map(|line| line.chars().take_while(|&c| text::is_whitespace(c)).count())
        .min()
        .unwrap_or(usize::MAX);
    let mut value = String::new();
    for line in lines {
        let content: &str = if text::is_blank(line) {
            ""
        } else {
            match line.char_indices().nth(indent) {
                Some((at, _)) => &line[at..],
                None => "",
            }
        };
        if !value.is_empty() {
            value.push(if literal || content.is_empty() { '\n' } else { ' ' });
        }
        value.push_str(content);
    }
    text::strip(&value).to_string()
}

fn double_quoted(raw: &str) -> String {
    let mut value = String::new();
    let mut chars = raw.chars().skip(1);
    while let Some(c) = chars.next() {
        if c == '"' {
            break;
        }
        if c == '\\' {
            match chars.next() {
                Some(escaped) => value.push(match escaped {
                    'n' => '\n',
                    't' => '\t',
                    '0' => '\0',
                    other => other, // \" \\ \/ and anything else stand for themselves
                }),
                None => value.push(c),
            }
        } else {
            value.push(c);
        }
    }
    value
}

fn single_quoted(raw: &str) -> String {
    let chars: Vec<char> = raw.chars().collect();
    let mut value = String::new();
    let mut i = 1;
    while i < chars.len() {
        let c = chars[i];
        if c == '\'' {
            if i + 1 < chars.len() && chars[i + 1] == '\'' {
                value.push('\''); // '' is an escaped quote
                i += 2;
                continue;
            }
            break;
        }
        value.push(c);
        i += 1;
    }
    value
}

/// In a plain value, " #" starts a comment.
fn strip_comment(value: &str) -> String {
    match value.find(" #") {
        Some(hash) => text::strip(&value[..hash]).to_string(),
        None => text::strip(value).to_string(),
    }
}
