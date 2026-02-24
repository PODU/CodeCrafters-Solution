//! Small string helpers with the same semantics as the Java string methods the
//! reference implementation uses (strip, isBlank, lines, regex \s, equalsIgnoreCase),
//! so skill files and prompts are split and trimmed exactly the same way.

/// Java's Character.isWhitespace: Unicode space separators except the
/// non-breaking ones, plus the ASCII control characters \t \n \x0B \f \r \x1C-\x1F.
pub fn is_whitespace(c: char) -> bool {
    matches!(
        c,
        '\t' | '\n'
            | '\u{0B}'
            | '\u{0C}'
            | '\r'
            | '\u{1C}'..='\u{1F}'
            | ' '
            | '\u{1680}'
            | '\u{2000}'..='\u{2006}'
            | '\u{2008}'..='\u{200A}'
            | '\u{2028}'
            | '\u{2029}'
            | '\u{205F}'
            | '\u{3000}'
    )
}

/// The regex class \s as Java's default (non-Unicode) regex flavour defines it.
pub fn is_regex_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\u{0B}' | '\u{0C}' | '\r')
}

/// String.strip()
pub fn strip(s: &str) -> &str {
    s.trim_matches(is_whitespace)
}

/// String.stripLeading()
pub fn strip_leading(s: &str) -> &str {
    s.trim_start_matches(is_whitespace)
}

/// String.isBlank()
pub fn is_blank(s: &str) -> bool {
    s.chars().all(is_whitespace)
}

/// Character.isWhitespace(s.charAt(0)), false for an empty string.
pub fn starts_with_whitespace(s: &str) -> bool {
    s.chars().next().is_some_and(is_whitespace)
}

/// String.lines(): splits on \n, \r and \r\n, with no trailing empty line.
pub fn lines(s: &str) -> Vec<&str> {
    let bytes = s.as_bytes();
    let mut lines = Vec::new();
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'\n' => {
                lines.push(&s[start..i]);
                i += 1;
                start = i;
            }
            b'\r' => {
                lines.push(&s[start..i]);
                i += 1;
                if i < bytes.len() && bytes[i] == b'\n' {
                    i += 1;
                }
                start = i;
            }
            _ => i += 1,
        }
    }
    if start < bytes.len() {
        lines.push(&s[start..]);
    }
    lines
}

/// The non-whitespace runs of s (regex \S+), each with its byte offset.
pub fn tokens(s: &str) -> Vec<(usize, &str)> {
    let mut tokens = Vec::new();
    let mut start: Option<usize> = None;
    for (i, c) in s.char_indices() {
        if is_regex_space(c) {
            if let Some(begin) = start.take() {
                tokens.push((begin, &s[begin..i]));
            }
        } else if start.is_none() {
            start = Some(i);
        }
    }
    if let Some(begin) = start {
        tokens.push((begin, &s[begin..]));
    }
    tokens
}

/// String.equalsIgnoreCase: characters match if they are equal, equal in
/// upper case, or equal in lower case after upper-casing.
pub fn equals_ignore_case(a: &str, b: &str) -> bool {
    let mut left = a.chars();
    let mut right = b.chars();
    loop {
        match (left.next(), right.next()) {
            (None, None) => return true,
            (Some(c1), Some(c2)) => {
                if c1 == c2 {
                    continue;
                }
                let u1 = to_upper(c1);
                let u2 = to_upper(c2);
                if u1 != u2 && to_lower(u1) != to_lower(u2) {
                    return false;
                }
            }
            _ => return false,
        }
    }
}

/// Character.toUpperCase: only one-to-one mappings apply.
fn to_upper(c: char) -> char {
    let mut mapped = c.to_uppercase();
    match (mapped.next(), mapped.next()) {
        (Some(u), None) => u,
        _ => c,
    }
}

/// Character.toLowerCase: only one-to-one mappings apply.
fn to_lower(c: char) -> char {
    let mut mapped = c.to_lowercase();
    match (mapped.next(), mapped.next()) {
        (Some(l), None) => l,
        _ => c,
    }
}
