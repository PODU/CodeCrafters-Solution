//! Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
//! frontmatter (name, description, ...) and a body of instructions.
//! https://agentskills.io/specification

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::frontmatter::Frontmatter;
use crate::text;

/// One skill. `folder` is how the skill's files are named in messages: relative
/// to the working directory when possible, like ".claude/skills/apple".
#[derive(Debug, Clone)]
pub struct Skill {
    pub name: String,
    pub description: String,
    pub body: String,
    pub folder: String,
    pub forked: bool,
    pub model_invocable: bool,
}

impl Skill {
    /// The body as the model gets it: the skill's location first, so relative paths in it make sense.
    pub fn instructions(&self, arguments: &str) -> String {
        format!(
            "Skill: {} (located at {})\nPaths in the instructions below are relative to that folder.\n\n{}",
            self.name,
            self.folder,
            substitute(&self.body, arguments)
        )
    }
}

/// The result of expanding the slash commands at the start of a prompt.
#[derive(Debug, Clone)]
pub struct Expansion {
    pub skills: Vec<Skill>,
    pub arguments: String,
}

#[derive(Debug, Default)]
pub struct Skills {
    /// In folder-name order, like the Java LinkedHashMap.
    by_name: Vec<Skill>,
}

impl Skills {
    /// Finds the skills under <cwd>/.claude/skills, sorted by folder name.
    pub fn discover(cwd: &Path) -> Result<Skills> {
        let mut skills = Skills::default();
        let root = cwd.join(".claude").join("skills");
        if !root.is_dir() {
            return Ok(skills);
        }
        let mut folders: Vec<PathBuf> = Vec::new();
        for entry in fs::read_dir(&root)? {
            let folder = entry?.path();
            if folder.join("SKILL.md").is_file() {
                folders.push(folder);
            }
        }
        folders.sort();
        for folder in folders {
            let source = fs::read_to_string(folder.join("SKILL.md"))?;
            let parsed = Frontmatter::parse(&source);
            // The standard says name must match the folder. If they disagree, the folder wins,
            // since that's what a /command refers to.
            let name = folder
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let description = parsed.fields.get("description").cloned().unwrap_or_default();
            let forked = parsed
                .fields
                .get("context")
                .is_some_and(|v| text::equals_ignore_case("fork", v));
            let model_invocable = !parsed
                .fields
                .get("disable-model-invocation")
                .is_some_and(|v| text::equals_ignore_case("true", v));
            let location = match folder.strip_prefix(cwd) {
                Ok(relative) => relative.to_string_lossy().replace('\\', "/"),
                Err(_) => folder.display().to_string(),
            };
            skills.by_name.push(Skill {
                name,
                description,
                body: parsed.body,
                folder: location,
                forked,
                model_invocable,
            });
        }
        Ok(skills)
    }

    pub fn is_empty(&self) -> bool {
        self.by_name.is_empty()
    }

    pub fn find(&self, name: &str) -> Option<&Skill> {
        self.by_name.iter().find(|skill| skill.name == name)
    }

    /// The catalog for the system prompt: names and descriptions only, never the bodies.
    pub fn catalog(&self) -> String {
        let mut text = String::from("You have access to the following skills:\n\n");
        for skill in &self.by_name {
            if skill.model_invocable {
                text.push_str("- ");
                text.push_str(&skill.name);
                text.push_str(": ");
                text.push_str(&skill.description);
                text.push('\n');
            }
        }
        text.push_str("\nIf a skill matches the user's request, call the Skill tool with its name\n");
        text.push_str("and follow the instructions it returns.");
        text
    }

    /// Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
    /// The first token that doesn't, and everything after it, is the argument text
    /// for all of them. A forked skill runs on its own, so it only expands as the
    /// first and only skill.
    pub fn expand(&self, prompt: &str) -> Expansion {
        let mut expanded: Vec<Skill> = Vec::new();
        let mut arguments_start = prompt.len();
        for (start, word) in text::tokens(prompt) {
            let skill = word.strip_prefix('/').and_then(|name| self.find(name));
            let stacks_with_previous = expanded.is_empty()
                || skill.is_some_and(|s| !s.forked && !expanded[0].forked);
            match skill {
                Some(skill) if stacks_with_previous => expanded.push(skill.clone()),
                _ => {
                    arguments_start = start;
                    break;
                }
            }
        }
        let arguments = if expanded.is_empty() {
            prompt.to_string()
        } else {
            text::strip(&prompt[arguments_start..]).to_string()
        };
        Expansion {
            skills: expanded,
            arguments,
        }
    }
}

/// Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
/// whitespace-separated argument, counting from 0). Missing ones become "".
/// A body without placeholders still sees its arguments, appended at the end,
/// as Claude Code does.
pub fn substitute(body: &str, arguments: &str) -> String {
    let words: Vec<&str> = if text::is_blank(arguments) {
        Vec::new()
    } else {
        text::strip(arguments)
            .split(text::is_regex_space)
            .filter(|word| !word.is_empty())
            .collect()
    };

    let bytes = body.as_bytes();
    let mut out = String::new();
    let mut found = false;
    let mut last = 0;
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'$' {
            if let Some((length, index)) = placeholder_at(&body[i..]) {
                found = true;
                out.push_str(&body[last..i]);
                match index {
                    None => out.push_str(arguments),
                    Some(digits) => {
                        let n = if digits.len() > 6 {
                            usize::MAX
                        } else {
                            digits.parse::<usize>().unwrap_or(usize::MAX)
                        };
                        out.push_str(words.get(n).copied().unwrap_or(""));
                    }
                }
                i += length;
                last = i;
                continue;
            }
        }
        i += 1;
    }
    if !found {
        return if text::is_blank(arguments) {
            body.to_string()
        } else {
            format!("{body}\n\nARGUMENTS: {arguments}")
        };
    }
    out.push_str(&body[last..]);
    out
}

/// Matches the regex \$ARGUMENTS\[(\d+)]|\$ARGUMENTS|\$(\d+) at the start of `text`
/// (which starts with '$'). Returns the match length and the index digits, if any.
fn placeholder_at(text: &str) -> Option<(usize, Option<&str>)> {
    let after = &text[1..];
    if let Some(rest) = after.strip_prefix("ARGUMENTS") {
        if let Some(inner) = rest.strip_prefix('[') {
            let digits = leading_digits(inner);
            if !digits.is_empty() && inner[digits.len()..].starts_with(']') {
                return Some((1 + "ARGUMENTS[".len() + digits.len() + 1, Some(digits)));
            }
        }
        return Some((1 + "ARGUMENTS".len(), None));
    }
    let digits = leading_digits(after);
    if digits.is_empty() {
        None
    } else {
        Some((1 + digits.len(), Some(digits)))
    }
}

fn leading_digits(s: &str) -> &str {
    let end = s.bytes().take_while(u8::is_ascii_digit).count();
    &s[..end]
}
