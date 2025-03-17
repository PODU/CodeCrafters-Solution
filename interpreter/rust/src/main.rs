mod ast;
mod ast_printer;
mod environment;
mod interpreter;
mod numbers;
mod parser;
mod reporter;
mod resolver;
mod scanner;
mod token;
mod value;

use std::env;
use std::fs;
use std::io::{self, BufWriter, Write};
use std::process::ExitCode;
use std::thread;

use interpreter::Interpreter;
use parser::Parser;
use reporter::Reporter;
use resolver::Resolver;
use scanner::Scanner;
use value::Value;

// Same exit codes as the book's jlox, which got them from sysexits.h.
const SYNTAX_ERROR: u8 = 65;
const RUNTIME_ERROR: u8 = 70;

/// The tree-walking interpreter recurses deeply for nested calls, so it runs on a thread with a big stack.
const STACK_SIZE: usize = 256 * 1024 * 1024;

fn main() -> ExitCode {
    let args: Vec<String> = env::args().collect();
    if args.len() < 3 {
        eprintln!("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>");
        return ExitCode::from(1);
    }

    let source = match fs::read_to_string(&args[2]) {
        Ok(source) => source,
        Err(error) => {
            eprintln!("Error reading file: {error}");
            return ExitCode::from(1);
        }
    };

    let command = args[1].clone();
    let worker = thread::Builder::new()
        .stack_size(STACK_SIZE)
        .spawn(move || run_command(&command, &source))
        .expect("failed to start the interpreter thread");
    ExitCode::from(worker.join().unwrap_or(101))
}

fn run_command(command: &str, source: &str) -> u8 {
    match command {
        "tokenize" => tokenize(source),
        "parse" => parse(source),
        "evaluate" => evaluate(source),
        "run" => run(source),
        _ => {
            eprintln!("Unknown command: {command}");
            1
        }
    }
}

/// Standard output, buffered and flushed once at the end, after any error has been printed.
fn stdout() -> Box<dyn Write> {
    Box::new(BufWriter::new(io::stdout()))
}

fn tokenize(source: &str) -> u8 {
    let mut reporter = Reporter::new();
    let tokens = Scanner::new(source, &mut reporter).scan_tokens();
    let mut out = stdout();
    for token in &tokens {
        let literal = numbers::describe_literal(&token.literal);
        let _ = writeln!(out, "{} {} {}", token.kind.name(), token.lexeme, literal);
    }
    let _ = out.flush();
    if reporter.had_error { SYNTAX_ERROR } else { 0 }
}

fn parse(source: &str) -> u8 {
    let mut reporter = Reporter::new();
    let tokens = Scanner::new(source, &mut reporter).scan_tokens();
    let Some(expression) = Parser::new(tokens, &mut reporter).parse_expression() else {
        return SYNTAX_ERROR;
    };
    if reporter.had_error {
        return SYNTAX_ERROR;
    }
    let mut out = stdout();
    let _ = writeln!(out, "{}", ast_printer::print(&expression));
    let _ = out.flush();
    0
}

fn evaluate(source: &str) -> u8 {
    let mut reporter = Reporter::new();
    let tokens = Scanner::new(source, &mut reporter).scan_tokens();
    let Some(expression) = Parser::new(tokens, &mut reporter).parse_expression() else {
        return SYNTAX_ERROR;
    };
    if reporter.had_error {
        return SYNTAX_ERROR;
    }

    let mut interpreter = Interpreter::new(stdout());
    let code = match interpreter.evaluate(&expression) {
        Ok(value) => {
            let text = match value {
                Value::Number(number) => numbers::compact(number),
                other => other.to_string(),
            };
            interpreter.write_line(&text);
            0
        }
        Err(error) => {
            reporter.runtime_error(&error);
            RUNTIME_ERROR
        }
    };
    interpreter.flush();
    code
}

fn run(source: &str) -> u8 {
    let mut reporter = Reporter::new();
    let tokens = Scanner::new(source, &mut reporter).scan_tokens();
    let program = Parser::new(tokens, &mut reporter).parse_program();
    if reporter.had_error {
        return SYNTAX_ERROR;
    }

    let mut interpreter = Interpreter::new(stdout());
    Resolver::new(&mut interpreter, &mut reporter).resolve(&program);
    if reporter.had_error {
        return SYNTAX_ERROR;
    }

    let code = match interpreter.interpret(&program) {
        Ok(()) => 0,
        Err(error) => {
            // Whatever the program printed before failing still belongs on screen first.
            interpreter.flush();
            reporter.runtime_error(&error);
            RUNTIME_ERROR
        }
    };
    interpreter.flush();
    code
}
