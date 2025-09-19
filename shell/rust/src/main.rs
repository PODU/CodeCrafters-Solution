mod builtins;
mod completer;
mod editor;
mod history;
mod parser;
mod runner;

use std::collections::{BTreeMap, HashMap};
use std::env;
use std::path::{Component, Path, PathBuf};
use std::process::ExitCode;

use builtins::Flow;
use editor::LineEditor;
use history::History;
use runner::JobTable;

const PROMPT: &str = "$ ";

/// The state that builtins are allowed to change.
pub struct Shell {
    pub cwd: PathBuf,
    /// A `None` value means declared without a value.
    pub variables: BTreeMap<String, Option<String>>,
    pub completion_scripts: HashMap<String, String>,
    pub history: History,
    pub jobs: JobTable,
}

impl Shell {
    /// Shell variables win, then the environment.
    pub fn variable(&self, name: &str) -> Option<String> {
        match self.variables.get(name) {
            Some(Some(value)) => Some(value.clone()),
            _ => env::var(name).ok(),
        }
    }

    /// An absolute, lexically normalised path. Symlinks are left alone, so `pwd` shows
    /// the path the user went through.
    pub fn resolve(&self, path: &str) -> PathBuf {
        let mut resolved = PathBuf::new();
        for component in self.cwd.join(path).components() {
            match component {
                Component::ParentDir => {
                    resolved.pop();
                }
                Component::CurDir => {}
                other => resolved.push(other),
            }
        }
        resolved
    }

    pub fn change_directory(&mut self, directory: PathBuf) {
        let _ = env::set_current_dir(&directory);
        self.cwd = directory;
    }

    fn execute(&mut self, line: &str) -> Flow {
        let parsed = match parser::parse(line, &|name: &str| self.variable(name)) {
            Ok(parsed) => parsed,
            Err(e) => {
                eprintln!("{e}");
                return Flow::Continue;
            }
        };
        if parsed.commands.is_empty() {
            return Flow::Continue;
        }
        let (mut pipeline, flow) = runner::start(self, &parsed.commands, parsed.background);
        if parsed.background {
            let command = line.trim().trim_end_matches('&').trim().to_string();
            let pid = pipeline.pid();
            let number = self.jobs.add(pipeline, command);
            println!("[{number}] {pid}");
        } else {
            pipeline.wait();
        }
        flow
    }
}

/// The two libc calls std doesn't wrap.
mod sys {
    unsafe extern "C" {
        fn signal(signum: i32, handler: usize) -> usize;
        fn kill(pid: i32, sig: i32) -> i32;
    }

    const SIGINT: i32 = 2;
    const SIGTERM: i32 = 15;

    extern "C" fn ignore_interrupt(_: i32) {}

    /// Ctrl-C goes to the whole foreground process group. It should stop the running
    /// command and leave the shell alone. A handler, unlike SIG_IGN, resets on exec.
    pub fn survive_interrupts() {
        let handler: extern "C" fn(i32) = ignore_interrupt;
        // SAFETY: installs a handler that does nothing, which is async-signal-safe.
        unsafe {
            signal(SIGINT, handler as usize);
        }
    }

    pub fn terminate(pid: u32) {
        // SAFETY: plain kill(2); at worst the process is already gone.
        unsafe {
            kill(pid as i32, SIGTERM);
        }
    }
}

fn main() -> ExitCode {
    sys::survive_interrupts();

    let mut shell = Shell {
        cwd: env::current_dir().unwrap_or_else(|_| PathBuf::from("/")),
        variables: BTreeMap::new(),
        completion_scripts: HashMap::new(),
        history: History::default(),
        jobs: JobTable::default(),
    };
    let mut editor = LineEditor::new();

    let history_file = env::var("HISTFILE").ok();
    if let Some(file) = &history_file {
        let path = shell.resolve(file);
        shell.history.load_at_startup(&path);
    }

    let mut status = 0;
    loop {
        shell.jobs.report(&mut std::io::stdout(), false);
        let Some(line) = editor.read_line(PROMPT, &shell) else { break };
        if line.trim().is_empty() {
            continue;
        }
        shell.history.add(&line);
        if let Flow::Exit(code) = shell.execute(&line) {
            status = code;
            break;
        }
    }
    editor.leave_raw_mode();

    if let Some(file) = &history_file {
        let path = shell.resolve(file);
        let _ = shell.history.append_unsaved_to(Path::new(&path));
    }
    ExitCode::from(status as u8)
}
