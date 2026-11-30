//! A small backtracking regex engine. It understands literals, `.`, `\d`, `\w`, `\s`
//! (and their opposites), `[classes]`, `^` and `$`, groups with `|`, the quantifiers
//! `*` `+` `?` `{n}` `{n,}` `{n,m}`, and backreferences like `\1`.
//!
//! Matching is continuation-passing: each node matches what it can and then hands
//! the rest of the line to "whatever comes next". If that fails, the node tries its
//! next option. That gets greedy quantifiers and backreferences right with no
//! special cases.

/// What each group captured so far, as `(start, end)` positions in the line.
type Captures = Vec<Option<(usize, usize)>>;

/// The continuation: called with the position a node stopped at.
type Next<'a> = dyn FnMut(usize, &mut Captures) -> bool + 'a;

#[derive(Debug)]
enum ClassItem {
    Single(char),
    Range(char, char),
    Shorthand(char),
}

#[derive(Debug)]
enum Node {
    /// Anything but a newline.
    Any,
    Literal(char),
    Shorthand(char),
    Class { negated: bool, items: Vec<ClassItem> },
    StartOfLine,
    EndOfLine,
    Sequence(Vec<Node>),
    Alternation(Vec<Node>),
    Group(usize, Box<Node>),
    Backreference(usize),
    /// body{min,max}, greedy. An unbounded max is `usize::MAX`.
    Repeat(Box<Node>, usize, usize),
}

pub struct Regex {
    root: Node,
    group_count: usize,
}

impl Regex {
    pub fn compile(pattern: &str) -> Result<Regex, String> {
        let mut parser = Parser {
            pattern: pattern.chars().collect(),
            position: 0,
            group_count: 0,
            max_backreference: 0,
        };
        let root = parser.parse_alternation()?;
        if parser.position < parser.pattern.len() {
            return Err("Unmatched ) or \\)".to_string());
        }
        if parser.max_backreference > parser.group_count {
            return Err("Invalid back reference".to_string());
        }
        Ok(Regex {
            root,
            group_count: parser.group_count,
        })
    }

    /// The leftmost match starting at or after `from`, as `(start, end)`. Among
    /// matches that start at the same place, the first one the pattern reaches wins.
    pub fn find(&self, text: &[char], from: usize) -> Option<(usize, usize)> {
        let matcher = Matcher { text };
        for start in from..=text.len() {
            let mut captures: Captures = vec![None; self.group_count + 1];
            let mut end = start;
            let mut accept = |position: usize, _: &mut Captures| {
                end = position;
                true
            };
            if matcher.matches(&self.root, start, &mut captures, &mut accept) {
                return Some((start, end));
            }
        }
        None
    }
}

struct Matcher<'t> {
    text: &'t [char],
}

impl Matcher<'_> {
    fn matches(&self, node: &Node, position: usize, captures: &mut Captures, next: &mut Next<'_>) -> bool {
        match node {
            Node::Any | Node::Literal(_) | Node::Shorthand(_) | Node::Class { .. } => {
                position < self.text.len()
                    && accepts(node, self.text[position])
                    && next(position + 1, captures)
            }
            Node::StartOfLine => position == 0 && next(position, captures),
            Node::EndOfLine => position == self.text.len() && next(position, captures),
            Node::Sequence(parts) => self.sequence(parts, position, captures, next),
            Node::Alternation(options) => options
                .iter()
                .any(|option| self.matches(option, position, captures, &mut *next)),
            Node::Group(number, body) => {
                let number = *number;
                let previous = captures[number];
                let mut close = |after: usize, captures: &mut Captures| {
                    captures[number] = Some((position, after));
                    if next(after, captures) {
                        return true;
                    }
                    // This path failed, so what it captured mustn't leak into the next one tried.
                    captures[number] = previous;
                    false
                };
                self.matches(body, position, captures, &mut close)
            }
            Node::Backreference(number) => match captures[*number] {
                None => false, // the group hasn't matched anything yet
                Some((start, end)) => {
                    let length = end - start;
                    position + length <= self.text.len()
                        && self.text[position..position + length] == self.text[start..end]
                        && next(position + length, captures)
                }
            },
            Node::Repeat(body, min, max) => self.repeat(body, *min, *max, 0, position, captures, next),
        }
    }

    fn sequence(&self, parts: &[Node], position: usize, captures: &mut Captures, next: &mut Next<'_>) -> bool {
        match parts.split_first() {
            None => next(position, captures),
            Some((first, rest)) => {
                let mut then = |after: usize, captures: &mut Captures| self.sequence(rest, after, captures, &mut *next);
                self.matches(first, position, captures, &mut then)
            }
        }
    }

    /// Takes as many repetitions as it can, then gives them back one at a time.
    #[allow(clippy::too_many_arguments)]
    fn repeat(
        &self,
        body: &Node,
        min: usize,
        max: usize,
        count: usize,
        position: usize,
        captures: &mut Captures,
        next: &mut Next<'_>,
    ) -> bool {
        if count < max {
            let mut again = |after: usize, captures: &mut Captures| {
                // A repetition that matched nothing would loop forever, so it only
                // counts while we still owe the minimum.
                (after != position || count < min)
                    && self.repeat(body, min, max, count + 1, after, captures, &mut *next)
            };
            if self.matches(body, position, captures, &mut again) {
                return true;
            }
        }
        count >= min && next(position, captures)
    }
}

fn accepts(node: &Node, ch: char) -> bool {
    match node {
        Node::Any => ch != '\n',
        Node::Literal(c) => ch == *c,
        Node::Shorthand(letter) => shorthand(*letter, ch),
        Node::Class { negated, items } => {
            let hit = items.iter().any(|item| match item {
                ClassItem::Single(c) => ch == *c,
                ClassItem::Range(from, to) => *from <= ch && ch <= *to,
                ClassItem::Shorthand(letter) => shorthand(*letter, ch),
            });
            hit != *negated
        }
        _ => false,
    }
}

fn is_shorthand(letter: char) -> bool {
    matches!(letter, 'd' | 'D' | 'w' | 'W' | 's' | 'S')
}

/// ASCII only, like grep in the C locale: \w doesn't cover accented letters.
fn shorthand(letter: char, ch: char) -> bool {
    let digit = ch.is_ascii_digit();
    let word = ch == '_' || ch.is_ascii_alphanumeric();
    let space = ch == ' ' || ('\u{09}'..='\u{0D}').contains(&ch);
    match letter {
        'd' => digit,
        'D' => !digit,
        'w' => word,
        'W' => !word,
        's' => space,
        'S' => !space,
        _ => false,
    }
}

struct Parser {
    pattern: Vec<char>,
    position: usize,
    group_count: usize,
    max_backreference: usize,
}

impl Parser {
    fn peek(&self) -> Option<char> {
        self.pattern.get(self.position).copied()
    }

    fn at(&self, index: usize) -> Option<char> {
        self.pattern.get(index).copied()
    }

    /// a|b|c, up to a closing ) or the end of the pattern.
    fn parse_alternation(&mut self) -> Result<Node, String> {
        let mut options = vec![self.parse_sequence()?];
        while self.peek() == Some('|') {
            self.position += 1;
            options.push(self.parse_sequence()?);
        }
        Ok(if options.len() == 1 {
            options.pop().unwrap()
        } else {
            Node::Alternation(options)
        })
    }

    fn parse_sequence(&mut self) -> Result<Node, String> {
        let mut parts = Vec::new();
        while let Some(c) = self.peek() {
            if c == '|' || c == ')' {
                break;
            }
            let atom = self.parse_atom()?;
            parts.push(self.parse_quantifiers(atom)?);
        }
        Ok(if parts.len() == 1 {
            parts.pop().unwrap()
        } else {
            Node::Sequence(parts)
        })
    }

    fn parse_quantifiers(&mut self, mut atom: Node) -> Result<Node, String> {
        loop {
            let (min, max) = match self.peek() {
                Some('*') => (0, usize::MAX),
                Some('+') => (1, usize::MAX),
                Some('?') => (0, 1),
                Some('{') => match self.parse_braces()? {
                    // Not a real quantifier, so the { stays an ordinary character.
                    None => return Ok(atom),
                    Some((min, max)) => {
                        atom = Node::Repeat(Box::new(atom), min, max);
                        continue;
                    }
                },
                _ => return Ok(atom),
            };
            self.position += 1;
            atom = Node::Repeat(Box::new(atom), min, max);
        }
    }

    fn read_number(&self, cursor: &mut usize) -> Option<usize> {
        let mut value: Option<usize> = None;
        while let Some(c) = self.at(*cursor) {
            let Some(digit) = c.to_digit(10) else { break };
            value = Some(value.unwrap_or(0).saturating_mul(10).saturating_add(digit as usize));
            *cursor += 1;
        }
        value
    }

    /// {n}, {n,} or {n,m}. Leaves the position alone and returns None if it's none of those.
    fn parse_braces(&mut self) -> Result<Option<(usize, usize)>, String> {
        let mut cursor = self.position + 1;
        let Some(min) = self.read_number(&mut cursor) else {
            return Ok(None);
        };
        let mut max = min;
        if self.at(cursor) == Some(',') {
            cursor += 1;
            max = self.read_number(&mut cursor).unwrap_or(usize::MAX);
        }
        if self.at(cursor) != Some('}') {
            return Ok(None);
        }
        if max < min {
            return Err("Invalid content of \\{\\}".to_string());
        }
        self.position = cursor + 1;
        Ok(Some((min, max)))
    }

    fn parse_atom(&mut self) -> Result<Node, String> {
        let c = self.pattern[self.position];
        self.position += 1;
        match c {
            '(' => {
                self.group_count += 1;
                let number = self.group_count; // numbered by where the ( is, so outer groups come first
                let body = self.parse_alternation()?;
                if self.peek() != Some(')') {
                    return Err("Unmatched ( or \\(".to_string());
                }
                self.position += 1;
                Ok(Node::Group(number, Box::new(body)))
            }
            '[' => self.parse_class(),
            '.' => Ok(Node::Any),
            '^' => Ok(Node::StartOfLine),
            '$' => Ok(Node::EndOfLine),
            '\\' => {
                let Some(escaped) = self.peek() else {
                    return Err("Trailing backslash".to_string());
                };
                self.position += 1;
                if ('1'..='9').contains(&escaped) {
                    let number = escaped as usize - '0' as usize;
                    self.max_backreference = self.max_backreference.max(number);
                    Ok(Node::Backreference(number))
                } else if is_shorthand(escaped) {
                    Ok(Node::Shorthand(escaped))
                } else {
                    Ok(Node::Literal(escaped))
                }
            }
            _ => Ok(Node::Literal(c)),
        }
    }

    /// [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets.
    fn parse_class(&mut self) -> Result<Node, String> {
        let negated = self.peek() == Some('^');
        if negated {
            self.position += 1;
        }
        let mut items = Vec::new();
        let mut first = true;
        loop {
            let Some(c) = self.peek() else {
                return Err("Unmatched [, [^, [:, [., or [=".to_string());
            };
            self.position += 1;
            if c == ']' && !first {
                break; // a ] straight after [ or [^ is just a character
            }
            first = false;

            if c == '\\' && self.position < self.pattern.len() {
                let escaped = self.pattern[self.position];
                self.position += 1;
                items.push(if is_shorthand(escaped) {
                    ClassItem::Shorthand(escaped)
                } else {
                    ClassItem::Single(escaped)
                });
            } else if self.peek() == Some('-') && self.at(self.position + 1).is_some_and(|to| to != ']') {
                let to = self.pattern[self.position + 1];
                self.position += 2;
                items.push(ClassItem::Range(c, to));
            } else {
                items.push(ClassItem::Single(c));
            }
        }
        Ok(Node::Class { negated, items })
    }
}

#[cfg(test)]
mod tests {
    use super::Regex;

    fn find(pattern: &str, text: &str) -> Option<String> {
        let chars: Vec<char> = text.chars().collect();
        Regex::compile(pattern)
            .unwrap()
            .find(&chars, 0)
            .map(|(s, e)| chars[s..e].iter().collect())
    }

    #[test]
    fn basics() {
        assert_eq!(find("(a|ab)", "ab").as_deref(), Some("a"));
        assert_eq!(find(r"(\w+) \1", "abc bc").as_deref(), Some("bc bc"));
        assert_eq!(find("(a*)*b", "aaac"), None);
        assert_eq!(find(r"(x)?\1y", "y"), None);
        assert_eq!(find("g.g", "x g\u{f8}g").as_deref(), Some("g\u{f8}g"));
        assert_eq!(find(r"\bcat\b", "cat"), None);
        assert!(Regex::compile("a{3,1}").is_err());
        assert!(Regex::compile("(abc").is_err());
    }
}
