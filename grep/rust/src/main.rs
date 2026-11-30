mod grep;
mod regex;

use std::env;
use std::process;
use std::thread;

use grep::{Color, Grep, Options};
use regex::Regex;

const USAGE: &str = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]";

fn fail(message: Option<&str>) -> ! {
    if let Some(message) = message {
        eprintln!("grep: {message}");
    }
    eprintln!("{USAGE}");
    process::exit(2);
}

fn main() {
    let args: Vec<String> = env::args_os()
        .skip(1)
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();

    let mut options = Options {
        only_matching: false,
        recursive: false,
        color: Color::Never,
    };
    let mut pattern: Option<String> = None;
    let mut files: Vec<String> = Vec::new();
    let mut options_over = false;

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if options_over || !arg.starts_with('-') || arg == "-" {
            if pattern.is_none() {
                pattern = Some(arg.clone());
            } else {
                files.push(arg.clone());
            }
        } else if arg == "--" {
            options_over = true;
        } else if arg.starts_with("--color") {
            let when = arg.strip_prefix("--color=").unwrap_or("auto");
            options.color = match when {
                "always" => Color::Always,
                "never" => Color::Never,
                "auto" => Color::Auto,
                _ => fail(Some(&format!("invalid argument '{when}' for '--color'"))),
            };
        } else if arg == "-e" && i + 1 < args.len() {
            i += 1;
            pattern = Some(args[i].clone());
        } else {
            // Short flags can be bunched together, as in -oE.
            for flag in arg.chars().skip(1) {
                match flag {
                    'E' => {} // extended syntax is the only kind we speak
                    'o' => options.only_matching = true,
                    'r' => options.recursive = true,
                    _ => fail(Some(&format!("invalid option -- '{flag}'"))),
                }
            }
        }
        i += 1;
    }

    let Some(pattern) = pattern else { fail(None) };
    let regex = match Regex::compile(&pattern) {
        Ok(regex) => regex,
        Err(message) => {
            eprintln!("grep: {message}");
            process::exit(2);
        }
    };

    // The matcher recurses once per character it walks over, so give it a big stack for long lines.
    let grep = Grep::new(regex, options);
    let worker = thread::Builder::new()
        .name("grep".to_string())
        .stack_size(512 * 1024 * 1024)
        .spawn(move || grep.run(&files))
        .expect("could not start the search thread");
    process::exit(worker.join().unwrap_or(2));
}
