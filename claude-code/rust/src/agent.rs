//! The agent loop: send the conversation to the model, run whatever tools it
//! asks for, send back their results, and repeat until it answers in plain text.

use std::rc::Rc;

use anyhow::{Result, bail};
use serde_json::{Map, Value, json};

use crate::chat_client::ChatClient;
use crate::skills::{Skill, Skills};
use crate::text;
use crate::tools::{self, Tools, as_text, as_text_or, string_property};

/// A safety net against a model that never stops calling tools. Real tasks need far fewer.
const MAX_TURNS: usize = 200;
/// Forked skills can call skills too. This stops a skill that keeps forking itself.
const MAX_SUBAGENT_DEPTH: usize = 3;

pub struct Agent {
    chat: ChatClient,
    tools: Tools,
    skills: Rc<Skills>,
    system_prompt: Option<String>, // None when there's nothing to say beyond the tools
    tool_specs: Vec<Value>,
}

impl Agent {
    pub fn new(chat: ChatClient, tools: Tools, skills: Rc<Skills>, system_prompt: Option<String>) -> Agent {
        let mut tool_specs = Vec::new();
        tools.add_specifications(&mut tool_specs);
        if !skills.is_empty() {
            tool_specs.push(tools::function(
                "Skill",
                "Load a skill's instructions into the conversation",
                json!({
                    "name": string_property("The name of the skill to use"),
                    "args": string_property("Optional arguments for the skill"),
                }),
                &["name"],
            ));
        }
        Agent {
            chat,
            tools,
            skills,
            system_prompt,
            tool_specs,
        }
    }

    pub fn new_conversation(&self) -> Vec<Value> {
        let mut messages = Vec::new();
        if let Some(system_prompt) = &self.system_prompt {
            messages.push(json!({ "role": "system", "content": system_prompt }));
        }
        messages
    }

    pub fn add_user_message(messages: &mut Vec<Value>, content: &str) {
        messages.push(json!({ "role": "user", "content": content }));
    }

    pub fn run(&mut self, messages: Vec<Value>) -> Result<String> {
        self.run_at_depth(messages, 0)
    }

    fn run_at_depth(&mut self, mut messages: Vec<Value>, depth: usize) -> Result<String> {
        for _ in 0..MAX_TURNS {
            let reply = self.chat.complete(&messages, &self.tool_specs)?;

            // Keep the assistant's turn exactly as needed for the next request: its
            // text, and its tool calls, which the tool results below refer back to.
            let mut assistant = Map::new();
            assistant.insert("role".to_string(), Value::from("assistant"));
            assistant.insert(
                "content".to_string(),
                reply.get("content").cloned().unwrap_or(Value::Null),
            );
            let tool_calls = match reply.get("tool_calls") {
                Some(Value::Array(calls)) if !calls.is_empty() => calls.clone(),
                _ => {
                    messages.push(Value::Object(assistant));
                    return Ok(text_of(reply.get("content")));
                }
            };
            assistant.insert("tool_calls".to_string(), Value::Array(tool_calls.clone()));
            messages.push(Value::Object(assistant));

            for call in &tool_calls {
                let function = call.get("function");
                let name = as_text(function.and_then(|f| f.get("name")));
                let raw_arguments = function.and_then(|f| f.get("arguments"));
                eprintln!("[tool] {} {}", name, as_text(raw_arguments));
                let result = self.execute(&name, &as_text_or(raw_arguments, ""), depth);
                messages.push(json!({
                    "role": "tool",
                    "tool_call_id": as_text(call.get("id")),
                    "content": result,
                }));
            }
        }
        bail!("the model was still calling tools after {MAX_TURNS} turns")
    }

    /// Runs one tool call. Failures go back to the model as the tool's result,
    /// so it can see what went wrong and try something else.
    fn execute(&mut self, name: &str, raw_arguments: &str, depth: usize) -> String {
        match self.try_execute(name, raw_arguments, depth) {
            Ok(result) => result,
            Err(e) => format!("Error: {e}"),
        }
    }

    fn try_execute(&mut self, name: &str, raw_arguments: &str, depth: usize) -> Result<String> {
        let arguments: Value = if text::is_blank(raw_arguments) {
            Value::Object(Map::new())
        } else {
            serde_json::from_str(raw_arguments)?
        };
        if text::equals_ignore_case(name, "Skill") {
            let requested = tools::text(&arguments, "name")?;
            let skill_arguments = as_text_or(arguments.get("args"), "");
            return self.invoke_skill(&requested, &skill_arguments, depth);
        }
        let result = self.tools.run(name, &arguments)?;
        Ok(result.unwrap_or_else(|| format!("Error: unknown tool {name}")))
    }

    /// The Skill tool. An ordinary skill's instructions come back as the result, and
    /// the model follows them. A forked skill runs in a subagent instead: a fresh
    /// conversation that starts from the skill's instructions alone. Only its answer
    /// comes back.
    fn invoke_skill(&mut self, requested: &str, arguments: &str, depth: usize) -> Result<String> {
        let name = requested.strip_prefix('/').unwrap_or(requested);
        let skill = match self.skills.find(name) {
            Some(skill) if skill.model_invocable => skill.clone(),
            _ => return Ok(format!("Error: no skill named {requested}")),
        };
        if !skill.forked {
            return Ok(skill.instructions(arguments));
        }
        if depth >= MAX_SUBAGENT_DEPTH {
            return Ok("Error: skills are nested too deeply to fork another subagent".to_string());
        }
        let answer = self.run_subagent(&skill, arguments, depth + 1)?;
        Ok(format!(
            "Skill {} ran in a separate context and returned: {}",
            skill.name, answer
        ))
    }

    /// A second run of the loop with a conversation of its own. It never sees the conversation that started it.
    pub fn run_subagent(&mut self, skill: &Skill, arguments: &str, depth: usize) -> Result<String> {
        let mut messages = self.new_conversation();
        Agent::add_user_message(&mut messages, &skill.instructions(arguments));
        self.run_at_depth(messages, depth)
    }
}

/// Message content is usually a string, but may be a list of parts.
fn text_of(content: Option<&Value>) -> String {
    match content {
        None | Some(Value::Null) => String::new(),
        Some(Value::Array(parts)) => parts
            .iter()
            .map(|part| as_text_or(part.get("text"), ""))
            .collect(),
        Some(other) => as_text(Some(other)),
    }
}
