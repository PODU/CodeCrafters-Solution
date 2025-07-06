//! Commit objects are plain text: headers, a blank line, then the message.

use anyhow::{Context, Result, bail};
use chrono::Local;

use crate::objects::Repository;

const AUTHOR: &str = "CodeCrafters Rust <rust@codecrafters.io>";

pub fn commit(repository: &Repository, tree: &str, parents: &[String], message: &str) -> Result<String> {
    let mut text = format!("tree {tree}\n");
    for parent in parents {
        text.push_str(&format!("parent {parent}\n"));
    }
    let when = timestamp();
    text.push_str(&format!("author {AUTHOR} {when}\n"));
    text.push_str(&format!("committer {AUTHOR} {when}\n"));
    text.push('\n');
    text.push_str(message);
    if !text.ends_with('\n') {
        text.push('\n'); // git always ends the message with a newline
    }
    repository.write("commit", text.as_bytes())
}

/// The tree a commit points to, from its first line: "tree <hash>".
pub fn tree_of(repository: &Repository, commit_hash: &str) -> Result<String> {
    let commit = repository.read(commit_hash)?;
    if commit.kind != "commit" {
        bail!("{commit_hash} is a {}, not a commit", commit.kind);
    }
    let text = String::from_utf8_lossy(&commit.content);
    let tree = text.lines().next().unwrap_or("").strip_prefix("tree ").context("commit has no tree")?;
    Ok(tree.trim().to_string())
}

/// Seconds since the epoch and the local UTC offset, like "1700000000 +0530".
fn timestamp() -> String {
    let now = Local::now();
    let offset_minutes = now.offset().local_minus_utc() / 60;
    let sign = if offset_minutes < 0 { '-' } else { '+' };
    let minutes = offset_minutes.abs();
    format!("{} {sign}{:02}{:02}", now.timestamp(), minutes / 60, minutes % 60)
}
