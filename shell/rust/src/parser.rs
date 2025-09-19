//! Turns a line into commands: quotes, escapes, `$VAR` expansion and the `|`, `&` and `>`
//! operators, in one pass. Expansion happens here because word splitting depends on the
//! quotes around a value.

#[derive(Debug, Clone)]
pub struct Redirection {
    /// 1 for stdout, 2 for stderr.
    pub fd: u8,
    pub target: String,
    pub append: bool,
}

#[derive(Debug, Clone, Default)]
pub struct Command {
    pub argv: Vec<String>,
    pub redirections: Vec<Redirection>,
}

#[derive(Debug)]
pub struct ParsedLine {
    pub commands: Vec<Command>,
    pub background: bool,
}

/// The token the parser choked on.
#[derive(Debug)]
pub struct SyntaxError(pub &'static str);

impl std::fmt::Display for SyntaxError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "syntax error near unexpected token `{}'", self.0)
    }
}

fn is_name_char(c: char) -> bool {
    c == '_' || c.is_ascii_alphanumeric()
}

pub fn is_valid_name(name: &str) -> bool {
    let mut chars = name.chars();
    match chars.next() {
        Some(first) if first == '_' || first.is_ascii_alphabetic() => chars.all(is_name_char),
        _ => false,
    }
}

pub fn parse(line: &str, lookup: &dyn Fn(&str) -> Option<String>) -> Result<ParsedLine, SyntaxError> {
    Parser {
        input: line.chars().collect(),
        lookup,
        pos: 0,
        word: String::new(),
        in_word: false,
        plain: true,
        commands: Vec::new(),
        current: Command::default(),
        has_content: false,
        expecting_target: false,
        target_fd: 1,
        target_append: false,
        background: false,
    }
    .run()
}

struct Parser<'a> {
    input: Vec<char>,
    lookup: &'a dyn Fn(&str) -> Option<String>,
    pos: usize,
    word: String,
    in_word: bool,
    plain: bool, // the current word has no quotes, escapes or expansions
    commands: Vec<Command>,
    current: Command,
    has_content: bool,
    expecting_target: bool,
    target_fd: u8,
    target_append: bool,
    background: bool,
}

impl Parser<'_> {
    fn at(&self, index: usize) -> Option<char> {
        self.input.get(index).copied()
    }

    fn run(mut self) -> Result<ParsedLine, SyntaxError> {
        while let Some(c) = self.at(self.pos) {
            match c {
                '\'' => self.single_quoted(),
                '"' => self.double_quoted(),
                '\\' => self.escape(),
                '$' => self.expansion(false),
                '|' => self.pipe()?,
                '&' => self.ampersand()?,
                '>' => self.redirection()?,
                '~' => self.tilde(),
                c if c.is_whitespace() => {
                    self.end_word();
                    self.pos += 1;
                }
                c => {
                    self.start_word();
                    self.word.push(c);
                    self.pos += 1;
                }
            }
        }

        self.end_word();
        if self.expecting_target {
            return Err(SyntaxError("newline"));
        }
        if self.has_content {
            self.end_command();
        } else if !self.commands.is_empty() {
            return Err(SyntaxError("newline")); // the line ended right after a |
        }
        Ok(ParsedLine { commands: self.commands, background: self.background })
    }

    fn single_quoted(&mut self) {
        self.start_quoted_word();
        let mut end = self.pos + 1;
        while end < self.input.len() && self.input[end] != '\'' {
            end += 1;
        }
        let text: String = self.input[self.pos + 1..end].iter().collect();
        self.word.push_str(&text);
        self.pos = end + 1;
    }

    fn double_quoted(&mut self) {
        self.start_quoted_word();
        self.pos += 1;
        while let Some(c) = self.at(self.pos) {
            if c == '"' {
                break;
            }
            match (c, self.at(self.pos + 1)) {
                ('\\', Some(next)) if "\"\\$`\n".contains(next) => {
                    self.word.push(next);
                    self.pos += 2;
                }
                ('$', _) => self.expansion(true),
                _ => {
                    self.word.push(c);
                    self.pos += 1;
                }
            }
        }
        self.pos += 1;
    }

    fn escape(&mut self) {
        self.start_quoted_word();
        if let Some(next) = self.at(self.pos + 1) {
            self.word.push(next);
        }
        self.pos += 2;
    }

    /// `$NAME` and `${NAME}`. Anything else starting with `$` is just a dollar sign.
    fn expansion(&mut self, quoted: bool) {
        let (start, end, next) = if self.at(self.pos + 1) == Some('{') {
            let start = self.pos + 2;
            match (start..self.input.len()).find(|&i| self.input[i] == '}') {
                Some(close) => (start, Some(close), close + 1),
                None => (start, None, 0),
            }
        } else {
            let start = self.pos + 1;
            let mut end = start;
            while end < self.input.len() && is_name_char(self.input[end]) {
                end += 1;
            }
            (start, Some(end), end)
        };

        let name: Option<String> = end.map(|end| self.input[start..end].iter().collect());
        let Some(name) = name.filter(|name| is_valid_name(name)) else {
            if !quoted {
                self.start_word();
            }
            self.word.push('$');
            self.pos += 1;
            return;
        };

        let value = (self.lookup)(&name);
        self.pos = next;
        self.plain = false;
        self.has_content = true;
        let Some(value) = value else {
            return; // an unset name adds nothing, not even an empty word
        };
        if quoted {
            self.word.push_str(&value);
            return;
        }
        for c in value.chars() {
            // unquoted values are split into words
            if c.is_whitespace() {
                self.end_word();
            } else {
                self.start_word();
                self.word.push(c);
            }
        }
        self.plain = false;
    }

    fn pipe(&mut self) -> Result<(), SyntaxError> {
        self.end_word();
        if self.expecting_target || !self.has_content {
            return Err(SyntaxError("|"));
        }
        self.end_command();
        self.pos += 1;
        Ok(())
    }

    fn ampersand(&mut self) -> Result<(), SyntaxError> {
        self.end_word();
        // There's no && or mid-line &, so the only legal place is the very end.
        let rest_is_blank = self.input[self.pos + 1..].iter().all(|c| c.is_whitespace());
        if self.expecting_target || !self.has_content || !rest_is_blank {
            return Err(SyntaxError("&"));
        }
        self.background = true;
        self.pos = self.input.len();
        Ok(())
    }

    fn redirection(&mut self) -> Result<(), SyntaxError> {
        let mut fd = 1;
        // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
        if self.in_word && self.plain && (self.word == "1" || self.word == "2") {
            fd = if self.word == "1" { 1 } else { 2 };
            self.word.clear();
            self.in_word = false;
        }
        self.end_word();
        if self.expecting_target {
            return Err(SyntaxError(">"));
        }
        let append = self.at(self.pos + 1) == Some('>');
        self.pos += if append { 2 } else { 1 };
        self.expecting_target = true;
        self.target_fd = fd;
        self.target_append = append;
        self.has_content = true;
        Ok(())
    }

    fn tilde(&mut self) {
        let stands_alone = match self.at(self.pos + 1) {
            None => true,
            Some(c) => c == '/' || c.is_whitespace(),
        };
        match (self.lookup)("HOME") {
            Some(home) if !self.in_word && stands_alone => {
                self.start_quoted_word();
                self.word.push_str(&home);
            }
            _ => {
                self.start_word();
                self.word.push('~');
            }
        }
        self.pos += 1;
    }

    fn start_word(&mut self) {
        if !self.in_word {
            self.in_word = true;
            self.plain = true;
        }
        self.has_content = true;
    }

    fn start_quoted_word(&mut self) {
        self.start_word();
        self.plain = false;
    }

    fn end_word(&mut self) {
        if !self.in_word {
            return;
        }
        let word = std::mem::take(&mut self.word);
        if self.expecting_target {
            self.current.redirections.push(Redirection { fd: self.target_fd, target: word, append: self.target_append });
            self.expecting_target = false;
        } else {
            self.current.argv.push(word);
        }
        self.in_word = false;
    }

    fn end_command(&mut self) {
        self.commands.push(std::mem::take(&mut self.current));
        self.has_content = false;
    }
}
