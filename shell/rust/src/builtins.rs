use std::env;
use std::fs;
use std::io::{ErrorKind, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use crate::Shell;
use crate::parser::is_valid_name;

pub const NAMES: [&str; 9] = ["cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"];

pub fn is_builtin(name: &str) -> bool {
    NAMES.contains(&name)
}

/// What a builtin asks of the main loop.
pub enum Flow {
    Continue,
    Exit(i32),
}

fn path_dirs() -> Vec<PathBuf> {
    env::var_os("PATH").map(|path| env::split_paths(&path).filter(|dir| !dir.as_os_str().is_empty()).collect()).unwrap_or_default()
}

pub fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

/// Full path of the first executable called `name` in PATH.
pub fn find_executable(name: &str) -> Option<PathBuf> {
    path_dirs().into_iter().map(|dir| dir.join(name)).find(|path| is_executable_file(path))
}

pub fn executables_starting_with(prefix: &str) -> Vec<String> {
    let mut names = Vec::new();
    for dir in path_dirs() {
        // PATH often lists directories that don't exist.
        let Ok(entries) = fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with(prefix) && is_executable_file(&entry.path()) {
                names.push(name);
            }
        }
    }
    names
}

/// Where running `name` would land: a PATH search, unless it contains a slash.
pub fn locate(shell: &Shell, name: &str) -> Option<PathBuf> {
    if !name.contains('/') {
        return find_executable(name);
    }
    let path = shell.resolve(name);
    is_executable_file(&path).then_some(path)
}

pub fn run(shell: &mut Shell, argv: &[String], out: &mut dyn Write, err: &mut dyn Write) -> Flow {
    let args = &argv[1..];
    // Write errors mean the reader went away, which a builtin can simply ignore.
    match argv[0].as_str() {
        "echo" => {
            let _ = writeln!(out, "{}", args.join(" "));
        }
        "exit" => {
            return Flow::Exit(args.first().map_or(0, |arg| arg.parse().unwrap_or(2)));
        }
        "pwd" => {
            let _ = writeln!(out, "{}", shell.cwd.display());
        }
        "cd" => cd(shell, args, err),
        "type" => type_builtin(shell, args, out, err),
        "history" => history(shell, args, out, err),
        "jobs" => shell.jobs.report(out, true),
        "complete" => complete(shell, args, out, err),
        "declare" => declare(shell, args, out, err),
        _ => {}
    }
    Flow::Continue
}

fn type_builtin(shell: &Shell, names: &[String], out: &mut dyn Write, err: &mut dyn Write) {
    for name in names {
        if is_builtin(name) {
            let _ = writeln!(out, "{name} is a shell builtin");
        } else if let Some(location) = locate(shell, name) {
            let _ = writeln!(out, "{name} is {}", location.display());
        } else {
            let _ = writeln!(err, "{name}: not found");
        }
    }
}

fn cd(shell: &mut Shell, args: &[String], err: &mut dyn Write) {
    let Some(target) = args.first().cloned().or_else(|| shell.variable("HOME")) else {
        let _ = writeln!(err, "cd: HOME not set");
        return;
    };
    // resolve() normalises lexically instead of following symlinks, so pwd shows the
    // path the user went through.
    let dir = shell.resolve(&target);
    match fs::metadata(&dir) {
        Ok(meta) if meta.is_dir() => shell.change_directory(dir),
        Ok(_) => {
            let _ = writeln!(err, "cd: {target}: Not a directory");
        }
        Err(_) => {
            let _ = writeln!(err, "cd: {target}: No such file or directory");
        }
    }
}

fn history(shell: &mut Shell, args: &[String], out: &mut dyn Write, err: &mut dyn Write) {
    let Some(option) = args.first().map(String::as_str) else {
        let _ = write!(out, "{}", shell.history.format(usize::MAX));
        return;
    };
    match option {
        "-r" | "-w" | "-a" => {
            let Some(file) = args.get(1).cloned().or_else(|| env::var("HISTFILE").ok()) else {
                let _ = writeln!(err, "history: {option}: needs a file name");
                return;
            };
            let path = shell.resolve(&file);
            let result = match option {
                "-r" => shell.history.read_from(&path),
                "-w" => shell.history.write_to(&path),
                _ => shell.history.append_unsaved_to(&path),
            };
            match result {
                Ok(()) => {}
                Err(e) if e.kind() == ErrorKind::NotFound => {
                    let _ = writeln!(err, "history: {file}: No such file or directory");
                }
                Err(e) => {
                    let _ = writeln!(err, "history: {file}: {e}");
                }
            }
        }
        "-c" => shell.history.clear(),
        _ => match option.parse::<usize>() {
            Ok(limit) if option.chars().all(|c| c.is_ascii_digit()) => {
                let _ = write!(out, "{}", shell.history.format(limit));
            }
            _ => {
                let _ = writeln!(err, "history: {option}: numeric argument required");
            }
        },
    }
}

fn complete(shell: &mut Shell, args: &[String], out: &mut dyn Write, err: &mut dyn Write) {
    let scripts = &mut shell.completion_scripts;
    let option = args.first().map_or("-p", String::as_str);
    let names = args.get(1..).unwrap_or(&[]);
    match option {
        "-C" => {
            if names.len() < 2 {
                let _ = writeln!(err, "complete: usage: complete -C script name [name ...]");
                return;
            }
            for name in &names[1..] {
                scripts.insert(name.clone(), names[0].clone());
            }
        }
        "-r" => {
            if names.is_empty() {
                scripts.clear();
            }
            for name in names {
                scripts.remove(name);
            }
        }
        "-p" => {
            let names: Vec<String> = if names.is_empty() {
                let mut all: Vec<String> = scripts.keys().cloned().collect();
                all.sort();
                all
            } else {
                names.to_vec()
            };
            for name in names {
                match scripts.get(&name) {
                    Some(script) => {
                        let _ = writeln!(out, "complete -C '{script}' {name}");
                    }
                    None => {
                        let _ = writeln!(err, "complete: {name}: no completion specification");
                    }
                }
            }
        }
        _ => {
            let _ = writeln!(err, "complete: {option}: invalid option");
        }
    }
}

fn declare(shell: &mut Shell, args: &[String], out: &mut dyn Write, err: &mut dyn Write) {
    if args.is_empty() || (args.len() == 1 && args[0] == "-p") {
        let names: Vec<String> = shell.variables.keys().cloned().collect(); // a BTreeMap, so sorted
        for name in names {
            describe(shell, &name, out, err);
        }
    } else if args[0] == "-p" {
        for name in &args[1..] {
            describe(shell, name, out, err);
        }
    } else {
        for assignment in args {
            let (name, value) = match assignment.split_once('=') {
                Some((name, value)) => (name, Some(value.to_string())),
                None => (assignment.as_str(), None),
            };
            if !is_valid_name(name) {
                let _ = writeln!(err, "declare: `{assignment}': not a valid identifier");
            } else if value.is_some() {
                shell.variables.insert(name.to_string(), value);
            } else {
                shell.variables.entry(name.to_string()).or_insert(None);
            }
        }
    }
}

fn describe(shell: &Shell, name: &str, out: &mut dyn Write, err: &mut dyn Write) {
    match shell.variables.get(name) {
        Some(Some(value)) => {
            let _ = writeln!(out, "declare -- {name}=\"{}\"", escape(value));
        }
        Some(None) => {
            let _ = writeln!(out, "declare -- {name}");
        }
        None => match env::var(name) {
            Ok(value) => {
                let _ = writeln!(out, "declare -x {name}=\"{}\"", escape(&value));
            }
            Err(_) => {
                let _ = writeln!(err, "declare: {name}: not found");
            }
        },
    }
}

fn escape(value: &str) -> String {
    let mut escaped = String::with_capacity(value.len());
    for c in value.chars() {
        if matches!(c, '\\' | '"' | '$' | '`') {
            escaped.push('\\');
        }
        escaped.push(c);
    }
    escaped
}
