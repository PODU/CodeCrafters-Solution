//! Code navigation through the course's language server, using the supplied
//! LspClient for transport. This module owns the document messages: which files
//! the server has open, and at which version.

use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use anyhow::{Result, anyhow, bail};
use serde_json::{Value, json};

use crate::lsp_client::LspClient;
use crate::tools::as_text;

pub struct LanguageServer {
    client: LspClient,
    /// ".py" -> "python", from the server's configuration.
    extension_to_language: HashMap<String, String>,
    /// The version last sent for each open document, keyed by URI.
    open_documents: HashMap<String, i64>,
}

impl LanguageServer {
    /// Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise returns None.
    pub fn connect_if_available() -> Result<Option<LanguageServer>> {
        if env::var_os("CODECRAFTERS_LSP_URL").is_none() {
            return Ok(None);
        }
        let client = LspClient::new()?;
        let configuration: Value = serde_json::from_str(&client.call("configuration", "{}")?)?;
        let mut extension_to_language = HashMap::new();
        if let Some(Value::Object(mapping)) = configuration.get("extensionToLanguage") {
            for (extension, language) in mapping {
                extension_to_language.insert(extension.clone(), as_text(Some(language)));
            }
        }
        Ok(Some(LanguageServer {
            client,
            extension_to_language,
            open_documents: HashMap::new(),
        }))
    }

    /// Runs a definition or references lookup. line and character are one-based,
    /// as the tool advertises them; the protocol counts from zero. The server's
    /// answer is returned as it came, so the model sees the real URIs and ranges.
    pub fn navigate(&mut self, operation: &str, file: &Path, line: i32, character: i32) -> Result<String> {
        let method = match operation {
            "goToDefinition" => "textDocument/definition",
            "findReferences" => "textDocument/references",
            _ => bail!("unknown LSP operation: {operation}"),
        };
        if line < 1 || character < 1 {
            bail!("line and character are one-based, so both must be at least 1");
        }
        let uri = self.ensure_open(file)?;

        let mut params = json!({
            "textDocument": { "uri": uri },
            "position": { "line": line - 1, "character": character - 1 },
        });
        if method == "textDocument/references" {
            // Include the definition itself, so the model sees every place that names the symbol.
            params["context"] = json!({ "includeDeclaration": true });
        }
        self.client.call("request", &message(method, params)?)
    }

    /// Tells the server a file changed on disk after a Write, so later lookups see
    /// the new code. Open documents get didChange with the next version; others are
    /// opened now with their new contents. Files the server doesn't handle are skipped.
    pub fn file_written(&mut self, file: &Path, contents: &str) -> Result<()> {
        let Some(language) = self.language_of(file) else {
            return Ok(());
        };
        let uri = file_uri(file);
        let Some(version) = self.open_documents.get(&uri).copied() else {
            return self.open(&uri, &language, contents);
        };
        // Full synchronization: the whole new text, with no range.
        let params = json!({
            "textDocument": { "uri": &uri, "version": version + 1 },
            "contentChanges": [ { "text": contents } ],
        });
        self.client.call("notify", &message("textDocument/didChange", params)?)?;
        self.open_documents.insert(uri, version + 1);
        Ok(())
    }

    /// Sends didOpen with the file's current contents unless the server already has it. Returns its URI.
    fn ensure_open(&mut self, file: &Path) -> Result<String> {
        let uri = file_uri(file);
        if !self.open_documents.contains_key(&uri) {
            let Some(language) = self.language_of(file) else {
                bail!("the language server doesn't handle {}", file_name(file));
            };
            let text = fs::read_to_string(file).map_err(|e| match e.kind() {
                // Java's NoSuchFileException / AccessDeniedException carry just the path as their message.
                ErrorKind::NotFound | ErrorKind::PermissionDenied => anyhow!("{}", file.display()),
                _ => anyhow!(e),
            })?;
            self.open(&uri, &language, &text)?;
        }
        Ok(uri)
    }

    fn open(&mut self, uri: &str, language: &str, text: &str) -> Result<()> {
        let params = json!({
            "textDocument": {
                "uri": uri,
                "languageId": language,
                "version": 1,
                "text": text,
            }
        });
        self.client.call("notify", &message("textDocument/didOpen", params)?)?;
        self.open_documents.insert(uri.to_string(), 1); // only once the server has really received it
        Ok(())
    }

    fn language_of(&self, file: &Path) -> Option<String> {
        let name = file.file_name()?.to_string_lossy().into_owned();
        let dot = name.rfind('.')?;
        self.extension_to_language.get(&name[dot..]).cloned()
    }
}

fn message(method: &str, params: Value) -> Result<String> {
    Ok(serde_json::to_string(&json!({ "method": method, "params": params }))?)
}

fn file_name(file: &Path) -> String {
    file.file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "null".to_string())
}

/// The same URI Java's Path.toUri() produces: "file://" plus the absolute path,
/// percent-encoding (upper-case hex) every byte outside the URI path characters,
/// with a trailing slash for a directory.
pub fn file_uri(file: &Path) -> String {
    let mut uri = String::from("file://");
    if cfg!(windows) {
        uri.push('/'); // file:///C:/...
    }
    for byte in path_bytes(file) {
        let allowed = byte.is_ascii_alphanumeric()
            || b"-_.!~*'()".contains(&byte)
            || b":@&=+$,;/".contains(&byte);
        if allowed {
            uri.push(byte as char);
        } else {
            uri.push_str(&format!("%{byte:02X}"));
        }
    }
    if !uri.ends_with('/') && file.is_dir() {
        uri.push('/');
    }
    uri
}

#[cfg(unix)]
fn path_bytes(file: &Path) -> Vec<u8> {
    use std::os::unix::ffi::OsStrExt;
    file.as_os_str().as_bytes().to_vec()
}

#[cfg(not(unix))]
fn path_bytes(file: &Path) -> Vec<u8> {
    file.to_string_lossy().replace('\\', "/").into_bytes()
}
