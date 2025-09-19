//! Starts programs and builtins and connects them with pipes.

use std::fs::{File, OpenOptions};
use std::io::{self, PipeReader, PipeWriter, Write};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command as Process, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::builtins::{self, Flow};
use crate::parser::Command;
use crate::{Shell, sys};

/// How long the rest of a pipeline gets once its last command is done.
const STRAGGLER_GRACE: Duration = Duration::from_millis(200);

/// Where a command's output goes. `None` means "wherever the pipeline sends it".
#[derive(Default)]
struct Targets {
    stdout: Option<PathBuf>,
    stderr: Option<PathBuf>,
}

/// Everything started for one line. Its fate is decided by the last command.
pub struct Pipeline {
    children: Vec<Child>,
    /// Index into `children` of the last command, if that one is a program.
    last: Option<usize>,
}

impl Pipeline {
    pub fn is_finished(&mut self) -> bool {
        match self.last {
            None => true,
            Some(i) => !matches!(self.children[i].try_wait(), Ok(None)),
        }
    }

    pub fn wait(&mut self) {
        if let Some(i) = self.last {
            let _ = self.children[i].wait();
        }
        // `tail -f f | head -n 5` would hang if we waited for tail, which only notices
        // that head is gone on its next write. So the rest get a moment, then stop.
        let deadline = Instant::now() + STRAGGLER_GRACE;
        while Instant::now() < deadline && self.children.iter_mut().any(|c| matches!(c.try_wait(), Ok(None))) {
            thread::sleep(Duration::from_millis(2));
        }
        self.stop_stragglers();
    }

    pub fn stop_stragglers(&mut self) {
        for child in &mut self.children {
            if matches!(child.try_wait(), Ok(None)) {
                sys::terminate(child.id());
                let _ = child.wait();
            }
        }
    }

    /// `[1] 1234` shows the last program, or the shell itself for an all-builtin job.
    pub fn pid(&self) -> u32 {
        self.last.or(self.children.len().checked_sub(1)).map_or(std::process::id(), |i| self.children[i].id())
    }
}

/// Starts a line's commands. Builtins run right here, one after another, once every
/// program is running (so whatever they write to already has a reader). Returns the
/// pipeline, and Exit if a lone foreground `exit` ran.
pub fn start(shell: &mut Shell, commands: &[Command], background: bool) -> (Pipeline, Flow) {
    let count = commands.len();
    let targets: Vec<Option<Targets>> = commands.iter().map(|c| open_redirections(shell, c)).collect();
    let programs: Vec<Option<PathBuf>> = commands
        .iter()
        .zip(&targets)
        .map(|(command, targets)| match (targets, command.argv.first()) {
            (Some(_), Some(name)) if !builtins::is_builtin(name) => builtins::locate(shell, name),
            _ => None,
        })
        .collect();

    // readers[i] is what command i reads from, writers[i] what it writes to.
    let mut readers: Vec<Option<PipeReader>> = (0..count).map(|_| None).collect();
    let mut writers: Vec<Option<PipeWriter>> = (0..count).map(|_| None).collect();
    for i in 0..count.saturating_sub(1) {
        match io::pipe() {
            Ok((reader, writer)) => {
                readers[i + 1] = Some(reader);
                writers[i] = Some(writer);
            }
            Err(e) => eprintln!("shell: {e}"),
        }
    }

    let mut pipeline = Pipeline { children: Vec::new(), last: None };
    for (i, command) in commands.iter().enumerate() {
        let (Some(program), Some(targets)) = (&programs[i], &targets[i]) else { continue };
        let stdin = match readers[i].take() {
            Some(reader) => Stdio::from(reader),
            None if i == 0 && !background => Stdio::inherit(),
            None => Stdio::null(),
        };
        let stdout = match (&targets.stdout, writers[i].take()) {
            (Some(path), _) => append_to(path),
            (None, Some(writer)) => Some(Stdio::from(writer)),
            (None, None) => Some(Stdio::inherit()),
        };
        let stderr = match &targets.stderr {
            Some(path) => append_to(path),
            None => Some(Stdio::inherit()),
        };
        let (Some(stdout), Some(stderr)) = (stdout, stderr) else { continue };
        // argv[0] stays as typed, so the program sees its own short name.
        let spawned = Process::new(program)
            .arg0(&command.argv[0])
            .args(&command.argv[1..])
            .current_dir(&shell.cwd)
            .stdin(stdin)
            .stdout(stdout)
            .stderr(stderr)
            .spawn();
        match spawned {
            Ok(child) => {
                pipeline.children.push(child);
                if i == count - 1 {
                    pipeline.last = Some(pipeline.children.len() - 1);
                }
            }
            Err(e) => eprintln!("{}: {e}", command.argv[0]),
        }
    }

    // Builtins never read stdin. Dropping the reading end makes the writer get SIGPIPE,
    // which is how `ls | type exit` stays quiet.
    readers.clear();

    let inline = count == 1 && !background;
    let mut flow = Flow::Continue;
    for (i, command) in commands.iter().enumerate() {
        if programs[i].is_some() {
            continue;
        }
        let Some(targets) = &targets[i] else { continue };
        let sink: Option<Box<dyn Write>> = writers[i].take().map(|w| Box::new(w) as Box<dyn Write>);
        let result = run_internally(shell, command, targets, sink, !inline);
        if let Flow::Exit(status) = result {
            flow = Flow::Exit(status);
        }
    }
    (pipeline, flow)
}

fn append_to(path: &PathBuf) -> Option<Stdio> {
    match OpenOptions::new().append(true).open(path) {
        Ok(file) => Some(Stdio::from(file)),
        Err(e) => {
            eprintln!("{}: {e}", path.display());
            None
        }
    }
}

/// Creates or truncates every target up front, like a shell does before running
/// anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite
/// itself. `None`, after complaining, if a target can't be opened.
fn open_redirections(shell: &Shell, command: &Command) -> Option<Targets> {
    let mut targets = Targets::default();
    for redirection in &command.redirections {
        let path = shell.resolve(&redirection.target);
        let opened = if path.is_dir() {
            Err(io::Error::other("directory"))
        } else if redirection.append {
            OpenOptions::new().create(true).append(true).open(&path)
        } else {
            File::create(&path)
        };
        if opened.is_err() {
            let reason = if path.is_dir() {
                "Is a directory"
            } else if path.parent().is_some_and(|parent| parent.is_dir()) {
                "Permission denied"
            } else {
                "No such file or directory"
            };
            eprintln!("{}: {reason}", redirection.target);
            return None;
        }
        if redirection.fd == 2 {
            targets.stderr = Some(path);
        } else {
            targets.stdout = Some(path);
        }
    }
    Some(targets)
}

/// Runs a builtin, or reports an unknown command, which obeys 2> just the same.
fn run_internally(shell: &mut Shell, command: &Command, targets: &Targets, sink: Option<Box<dyn Write>>, in_subshell: bool) -> Flow {
    let Some(name) = command.argv.first() else { return Flow::Continue };
    let open = |path: &PathBuf| -> Option<Box<dyn Write>> {
        match OpenOptions::new().append(true).open(path) {
            Ok(file) => Some(Box::new(file) as Box<dyn Write>),
            Err(e) => {
                eprintln!("{name}: {e}");
                None
            }
        }
    };
    let mut out: Box<dyn Write> = match &targets.stdout {
        Some(path) => match open(path) {
            Some(file) => file,
            None => return Flow::Continue,
        },
        None => sink.unwrap_or_else(|| Box::new(io::stdout()) as Box<dyn Write>),
    };
    let mut err: Box<dyn Write> = match &targets.stderr {
        Some(path) => match open(path) {
            Some(file) => file,
            None => return Flow::Continue,
        },
        None => Box::new(io::stderr()),
    };

    let mut flow = Flow::Continue;
    if !builtins::is_builtin(name) {
        let _ = writeln!(err, "{name}: command not found");
    } else if !(in_subshell && (name == "cd" || name == "exit")) {
        // In a pipeline each part is really a subshell, so cd and exit can't affect us.
        flow = builtins::run(shell, &command.argv, &mut *out, &mut *err);
    }
    let _ = out.flush();
    let _ = err.flush();
    flow
}

struct Job {
    number: usize,
    pipeline: Pipeline,
    command: String,
}

/// Background job bookkeeping.
#[derive(Default)]
pub struct JobTable {
    jobs: Vec<Job>,
}

impl JobTable {
    /// One above the newest job's number, so numbers free up as jobs finish.
    pub fn add(&mut self, pipeline: Pipeline, command: String) -> usize {
        let number = self.jobs.last().map_or(1, |job| job.number + 1);
        self.jobs.push(Job { number, pipeline, command });
        number
    }

    /// Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished.
    pub fn report(&mut self, out: &mut dyn Write, include_running: bool) {
        let total = self.jobs.len();
        let mut remaining = Vec::with_capacity(total);
        for (i, mut job) in std::mem::take(&mut self.jobs).into_iter().enumerate() {
            let marker = match total - 1 - i {
                0 => '+',
                1 => '-',
                _ => ' ',
            };
            if job.pipeline.is_finished() {
                let _ = writeln!(out, "[{}]{marker}  {:<24}{}", job.number, "Done", job.command);
                job.pipeline.stop_stragglers();
            } else {
                if include_running {
                    let _ = writeln!(out, "[{}]{marker}  {:<24}{} &", job.number, "Running", job.command);
                }
                remaining.push(job);
            }
        }
        self.jobs = remaining;
        let _ = out.flush();
    }
}
