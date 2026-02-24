//! The file and shell tools: their specifications for the model, and what they do when called.

use std::fs;
use std::io::{ErrorKind, Read};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use serde_json::{Value, json};

use crate::language_server::LanguageServer;

const BASH_TIMEOUT_SECONDS: u64 = 120;
/// In UTF-16 code units, like Java's String.length().
const MAX_OUTPUT: usize = 100_000;

const PATH_DESCRIPTION: &str = "Absolute path, or a path relative to the agent's current working directory.";

pub struct Tools {
    cwd: PathBuf,
    language_server: Option<LanguageServer>, // None when there's no server to keep in sync
}

impl Tools {
    pub fn new(cwd: PathBuf, language_server: Option<LanguageServer>) -> Tools {
        Tools {
            cwd,
            language_server,
        }
    }

    pub fn add_specifications(&self, tools: &mut Vec<Value>) {
        tools.push(function(
            "Read",
            "Read and return the contents of a file",
            json!({ "file_path": string_property(PATH_DESCRIPTION) }),
            &["file_path"],
        ));

        tools.push(function(
            "Write",
            "Write content to a file",
            json!({
                "file_path": string_property(PATH_DESCRIPTION),
                "content": string_property("The content to write to the file"),
            }),
            &["file_path", "content"],
        ));

        tools.push(function(
            "Bash",
            "Execute a shell command",
            json!({ "command": string_property("The command to execute") }),
            &["command"],
        ));

        if self.language_server.is_some() {
            tools.push(function(
                "LSP",
                "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.",
                json!({
                    "operation": { "type": "string", "enum": ["goToDefinition", "findReferences"] },
                    "filePath": string_property(PATH_DESCRIPTION),
                    "line": {
                        "type": "integer",
                        "minimum": 1,
                        "description": "1-based line number of the symbol.",
                    },
                    "character": {
                        "type": "integer",
                        "minimum": 1,
                        "description": "1-based character offset in UTF-16 code units (same as character count for ASCII).",
                    },
                }),
                &["operation", "filePath", "line", "character"],
            ));
        }
    }

    /// Runs one of this module's tools, or returns None if the name isn't one of them.
    pub fn run(&mut self, name: &str, arguments: &Value) -> Result<Option<String>> {
        let result = match name.to_lowercase().as_str() {
            "read" => {
                let file = self.path(arguments, "file_path")?;
                read(&file)?
            }
            "write" => {
                let file = self.path(arguments, "file_path")?;
                let content = text(arguments, "content")?;
                self.write(&file, &content)?
            }
            "bash" => {
                let command = text(arguments, "command")?;
                self.bash(&command)?
            }
            "lsp" => {
                if self.language_server.is_none() {
                    return Ok(Some("Error: no language server is configured".to_string()));
                }
                let operation = text(arguments, "operation")?;
                let file = self.path(arguments, "filePath")?;
                let line = as_int(arguments.get("line"));
                let character = as_int(arguments.get("character"));
                match self.language_server.as_mut() {
                    Some(server) => server.navigate(&operation, &file, line, character)?,
                    None => unreachable!("checked above"),
                }
            }
            _ => return Ok(None),
        };
        Ok(Some(result))
    }

    fn write(&mut self, file: &Path, content: &str) -> Result<String> {
        if let Some(parent) = file.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(file, content)?;
        // The file is saved first, so the server is told about what's really on disk.
        if let Some(server) = self.language_server.as_mut() {
            server.file_written(file, content)?;
        }
        Ok(format!("Wrote {} bytes to {}", content.len(), file.display()))
    }

    /// Runs the command with bash in the working directory. stdout and stderr come back together.
    fn bash(&self, command: &str) -> Result<String> {
        // One pipe for both streams, so their output interleaves as the command wrote it.
        let (mut reader, writer) = std::io::pipe()?;
        let error_writer = writer.try_clone()?;
        let mut child = {
            let mut process = Command::new("bash");
            process
                .arg("-c")
                .arg(command)
                .current_dir(&self.cwd)
                .stdin(Stdio::null()) // commands can't wait on our stdin
                .stdout(writer)
                .stderr(error_writer);
            process.spawn()?
            // `process` is dropped here, closing our copies of the pipe's write end,
            // so the reader sees end-of-file once the command (and its children) exit.
        };

        // Read on another thread, so a chatty command can't fill the pipe and stall.
        let output = Arc::new(Mutex::new(Vec::<u8>::new()));
        let (done_sender, done) = mpsc::channel::<()>();
        {
            let output = Arc::clone(&output);
            thread::spawn(move || {
                let mut buffer = [0u8; 8192];
                loop {
                    match reader.read(&mut buffer) {
                        Ok(0) => break,
                        Ok(n) => {
                            if let Ok(mut collected) = output.lock() {
                                collected.extend_from_slice(&buffer[..n]);
                            }
                        }
                        Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                        Err(_) => break, // the process went away; whatever was read so far is kept
                    }
                }
                let _ = done_sender.send(());
            });
        }

        let deadline = Instant::now() + Duration::from_secs(BASH_TIMEOUT_SECONDS);
        let status = loop {
            if let Some(status) = child.try_wait()? {
                break Some(status);
            }
            if Instant::now() >= deadline {
                break None;
            }
            thread::sleep(Duration::from_millis(10));
        };

        let Some(status) = status else {
            let _ = child.kill();
            let _ = child.wait();
            let _ = done.recv_timeout(Duration::from_secs(1));
            return Ok(format!(
                "{}\nError: command timed out after {} seconds",
                truncate(&collected_text(&output)),
                BASH_TIMEOUT_SECONDS
            ));
        };
        let _ = done.recv(); // wait for the reader to reach end-of-file
        let result = truncate(&collected_text(&output));
        let exit_code = exit_code(status);
        if exit_code == 0 {
            return Ok(result);
        }
        let separator = if result.is_empty() || result.ends_with('\n') { "" } else { "\n" };
        Ok(format!("{result}{separator}Exit code: {exit_code}"))
    }

    fn path(&self, arguments: &Value, field: &str) -> Result<PathBuf> {
        Ok(normalize(&self.cwd.join(text(arguments, field)?)))
    }
}

/// Wraps a tool as {"type": "function", "function": {...}} for the request.
pub fn function(name: &str, description: &str, properties: Value, required: &[&str]) -> Value {
    json!({
        "type": "function",
        "function": {
            "name": name,
            "description": description,
            "parameters": {
                "type": "object",
                "properties": properties,
                "required": required,
            },
        },
    })
}

pub fn string_property(description: &str) -> Value {
    json!({ "type": "string", "description": description })
}

/// The contents exactly as they are, so the model can quote them.
fn read(file: &Path) -> Result<String> {
    match fs::read_to_string(file) {
        Ok(contents) => Ok(contents),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(format!("Error: file not found: {}", file.display())),
        Err(e) => Err(e.into()),
    }
}

fn collected_text(output: &Arc<Mutex<Vec<u8>>>) -> String {
    match output.lock() {
        Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
        Err(_) => String::new(),
    }
}

/// Like Java's Process.exitValue(): a command killed by a signal reports 128 + the signal.
fn exit_code(status: ExitStatus) -> i32 {
    if let Some(code) = status.code() {
        return code;
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = status.signal() {
            return 128 + signal;
        }
    }
    -1
}

/// Truncates to MAX_OUTPUT UTF-16 code units, as the Java String.length() limit does.
fn truncate(output: &str) -> String {
    let total = output.encode_utf16().count();
    if total <= MAX_OUTPUT {
        return output.to_string();
    }
    let mut units = 0;
    let mut end = 0;
    for (at, c) in output.char_indices() {
        if units + c.len_utf16() > MAX_OUTPUT {
            break;
        }
        units += c.len_utf16();
        end = at + c.len_utf8();
    }
    format!(
        "{}\n... (output truncated, {} more characters)",
        &output[..end],
        total - MAX_OUTPUT
    )
}

/// Java's Path.normalize(): drops "." and resolves ".." lexically.
fn normalize(path: &Path) -> PathBuf {
    let mut parts: Vec<Component> = Vec::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => match parts.last().copied() {
                Some(Component::Normal(_)) => {
                    parts.pop();
                }
                Some(Component::RootDir) | Some(Component::Prefix(_)) => {}
                _ => parts.push(component),
            },
            other => parts.push(other),
        }
    }
    parts.iter().collect()
}

/// A required argument as text: strings as they are, anything else as its JSON.
pub fn text(arguments: &Value, field: &str) -> Result<String> {
    match arguments.get(field) {
        None | Some(Value::Null) => bail!("missing required argument: {field}"),
        Some(Value::String(value)) => Ok(value.clone()),
        Some(value) => Ok(value.to_string()),
    }
}

/// Jackson's JsonNode.asText(): strings as they are, numbers and booleans
/// printed, null as "null", and objects, arrays or a missing node as "".
pub fn as_text(value: Option<&Value>) -> String {
    match value {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        Some(Value::Bool(b)) => b.to_string(),
        Some(Value::Null) => "null".to_string(),
        _ => String::new(),
    }
}

/// Jackson's JsonNode.asText(defaultValue): the default for a missing or null node.
pub fn as_text_or(value: Option<&Value>, default: &str) -> String {
    match value {
        None | Some(Value::Null) => default.to_string(),
        Some(value) => as_text(Some(value)),
    }
}

/// Jackson's JsonNode.asInt(0): numbers are truncated to int, numeric strings
/// are parsed, booleans are 1 or 0, and anything else is 0.
pub fn as_int(value: Option<&Value>) -> i32 {
    match value {
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                i as i32
            } else if let Some(u) = n.as_u64() {
                u as i32
            } else {
                n.as_f64().map_or(0, |f| f as i32)
            }
        }
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            trimmed
                .parse::<i32>()
                .ok()
                .or_else(|| trimmed.parse::<f64>().ok().map(|f| f as i32))
                .unwrap_or(0)
        }
        Some(Value::Bool(b)) => i32::from(*b),
        _ => 0,
    }
}
