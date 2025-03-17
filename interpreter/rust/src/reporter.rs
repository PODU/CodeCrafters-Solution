use crate::interpreter::RuntimeError;
use crate::token::{Token, TokenType};

/// Prints compile and runtime errors in the format the tests expect, and remembers whether there were any.
pub struct Reporter {
    pub had_error: bool,
}

impl Reporter {
    pub fn new() -> Self {
        Reporter { had_error: false }
    }

    pub fn error_line(&mut self, line: usize, message: &str) {
        self.report(line, "", message);
    }

    pub fn error_token(&mut self, token: &Token, message: &str) {
        if token.kind == TokenType::Eof {
            self.report(token.line, " at end", message);
        } else {
            let location = format!(" at '{}'", token.lexeme);
            self.report(token.line, &location, message);
        }
    }

    pub fn runtime_error(&self, error: &RuntimeError) {
        eprintln!("{}\n[line {}]", error.message, error.line);
    }

    fn report(&mut self, line: usize, location: &str, message: &str) {
        eprintln!("[line {line}] Error{location}: {message}");
        self.had_error = true;
    }
}
