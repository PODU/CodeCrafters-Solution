use std::rc::Rc;

use crate::reporter::Reporter;
use crate::token::{Token, TokenLiteral, TokenType};

/// Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end.
pub struct Scanner<'a> {
    source: Vec<char>,
    reporter: &'a mut Reporter,
    tokens: Vec<Token>,
    start: usize,
    current: usize,
    line: usize,
}

impl<'a> Scanner<'a> {
    pub fn new(source: &str, reporter: &'a mut Reporter) -> Self {
        Scanner {
            source: source.chars().collect(),
            reporter,
            tokens: Vec::new(),
            start: 0,
            current: 0,
            line: 1,
        }
    }

    pub fn scan_tokens(mut self) -> Vec<Token> {
        while !self.is_at_end() {
            self.start = self.current;
            self.scan_token();
        }
        self.tokens.push(Token {
            kind: TokenType::Eof,
            lexeme: Rc::from(""),
            literal: TokenLiteral::None,
            line: self.line,
        });
        self.tokens
    }

    fn scan_token(&mut self) {
        let c = self.advance();
        match c {
            '(' => self.add(TokenType::LeftParen),
            ')' => self.add(TokenType::RightParen),
            '{' => self.add(TokenType::LeftBrace),
            '}' => self.add(TokenType::RightBrace),
            ',' => self.add(TokenType::Comma),
            '.' => self.add(TokenType::Dot),
            '-' => self.add(TokenType::Minus),
            '+' => self.add(TokenType::Plus),
            ';' => self.add(TokenType::Semicolon),
            '*' => self.add(TokenType::Star),
            '!' => self.add_either('=', TokenType::BangEqual, TokenType::Bang),
            '=' => self.add_either('=', TokenType::EqualEqual, TokenType::Equal),
            '<' => self.add_either('=', TokenType::LessEqual, TokenType::Less),
            '>' => self.add_either('=', TokenType::GreaterEqual, TokenType::Greater),
            '/' => {
                if self.matches('/') {
                    // A comment runs to the end of the line.
                    while self.peek() != '\n' && !self.is_at_end() {
                        self.advance();
                    }
                } else {
                    self.add(TokenType::Slash);
                }
            }
            ' ' | '\r' | '\t' => {}
            '\n' => self.line += 1,
            '"' => self.string(),
            c if c.is_ascii_digit() => self.number(),
            c if is_alpha(c) => self.identifier(),
            c => {
                let message = format!("Unexpected character: {c}");
                self.reporter.error_line(self.line, &message);
            }
        }
    }

    fn string(&mut self) {
        while self.peek() != '"' && !self.is_at_end() {
            if self.peek() == '\n' {
                self.line += 1; // strings may span lines
            }
            self.advance();
        }
        if self.is_at_end() {
            self.reporter.error_line(self.line, "Unterminated string.");
            return;
        }
        self.advance(); // the closing quote
        let value: String = self.source[self.start + 1..self.current - 1].iter().collect();
        self.add_literal(TokenType::Str, TokenLiteral::Str(Rc::from(value)));
    }

    fn number(&mut self) {
        while self.peek().is_ascii_digit() {
            self.advance();
        }
        // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
        if self.peek() == '.' && self.peek_next().is_ascii_digit() {
            self.advance();
            while self.peek().is_ascii_digit() {
                self.advance();
            }
        }
        let text: String = self.source[self.start..self.current].iter().collect();
        let value = text.parse::<f64>().unwrap_or(0.0);
        self.add_literal(TokenType::Number, TokenLiteral::Number(value));
    }

    fn identifier(&mut self) {
        while is_alpha(self.peek()) || self.peek().is_ascii_digit() {
            self.advance();
        }
        let text: String = self.source[self.start..self.current].iter().collect();
        let kind = keyword(&text).unwrap_or(TokenType::Identifier);
        self.add(kind);
    }

    fn matches(&mut self, expected: char) -> bool {
        if self.is_at_end() || self.source[self.current] != expected {
            return false;
        }
        self.current += 1;
        true
    }

    fn peek(&self) -> char {
        if self.is_at_end() { '\0' } else { self.source[self.current] }
    }

    fn peek_next(&self) -> char {
        self.source.get(self.current + 1).copied().unwrap_or('\0')
    }

    fn advance(&mut self) -> char {
        let c = self.source[self.current];
        self.current += 1;
        c
    }

    fn is_at_end(&self) -> bool {
        self.current >= self.source.len()
    }

    /// Adds `matched` if the next character is `expected` (consuming it), else `single`.
    fn add_either(&mut self, expected: char, matched: TokenType, single: TokenType) {
        let kind = if self.matches(expected) { matched } else { single };
        self.add(kind);
    }

    fn add(&mut self, kind: TokenType) {
        self.add_literal(kind, TokenLiteral::None);
    }

    fn add_literal(&mut self, kind: TokenType, literal: TokenLiteral) {
        let lexeme: String = self.source[self.start..self.current].iter().collect();
        self.tokens.push(Token {
            kind,
            lexeme: Rc::from(lexeme),
            literal,
            line: self.line,
        });
    }
}

fn is_alpha(c: char) -> bool {
    c.is_ascii_alphabetic() || c == '_'
}

fn keyword(text: &str) -> Option<TokenType> {
    let kind = match text {
        "and" => TokenType::And,
        "class" => TokenType::Class,
        "else" => TokenType::Else,
        "false" => TokenType::False,
        "for" => TokenType::For,
        "fun" => TokenType::Fun,
        "if" => TokenType::If,
        "nil" => TokenType::Nil,
        "or" => TokenType::Or,
        "print" => TokenType::Print,
        "return" => TokenType::Return,
        "super" => TokenType::Super,
        "this" => TokenType::This,
        "true" => TokenType::True,
        "var" => TokenType::Var,
        "while" => TokenType::While,
        _ => return None,
    };
    Some(kind)
}
