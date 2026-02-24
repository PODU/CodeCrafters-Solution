mod agent;
mod chat_client;
mod frontmatter;
mod language_server;
mod lsp_client;
mod skills;
mod text;
mod tools;

use std::env;
use std::io::Write;
use std::process;
use std::rc::Rc;

use anyhow::Result;

use agent::Agent;
use chat_client::ChatClient;
use language_server::LanguageServer;
use skills::Skills;
use tools::Tools;

const LSP_GUIDANCE: &str = "Use LSP for code navigation. Tool positions are one-based UTF-16.\n\
Edit files with Write so the language server sees changes.";

/// ./your_program.sh -p "<prompt>"
fn main() {
    let args: Vec<String> = env::args_os()
        .skip(1)
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();
    if args.len() < 2 || args[0] != "-p" {
        eprintln!("Usage: program -p <prompt>");
        process::exit(1);
    }
    let prompt = &args[1];

    let api_key = env::var("OPENROUTER_API_KEY").unwrap_or_default();
    let base_url = match env::var("OPENROUTER_BASE_URL") {
        Ok(url) if !url.is_empty() => url,
        _ => "https://openrouter.ai/api/v1".to_string(),
    };
    if api_key.is_empty() {
        eprintln!("OPENROUTER_API_KEY is not set");
        process::exit(1);
    }

    let mut out = std::io::stdout().lock();
    match run(&base_url, &api_key, prompt) {
        Ok(answer) => {
            let _ = out.write_all(answer.as_bytes());
            let _ = out.flush();
        }
        Err(e) => {
            let _ = out.flush();
            eprintln!("Error: {e}");
            process::exit(1);
        }
    }
}

fn run(base_url: &str, api_key: &str, prompt: &str) -> Result<String> {
    let cwd = env::current_dir()?;

    // Everything the model is told about up front has to be ready before the first request,
    // including the language server's configuration.
    let language_server = LanguageServer::connect_if_available()?;
    let skills = Rc::new(Skills::discover(&cwd)?);

    let mut parts: Vec<String> = Vec::new();
    if !skills.is_empty() {
        parts.push(skills.catalog());
    }
    if language_server.is_some() {
        parts.push(LSP_GUIDANCE.to_string());
    }
    let system_prompt = if parts.is_empty() {
        None
    } else {
        Some(parts.join("\n\n"))
    };

    let tools = Tools::new(cwd, language_server);
    let chat = ChatClient::new(base_url, api_key)?;
    let mut agent = Agent::new(chat, tools, Rc::clone(&skills), system_prompt);
    answer(&mut agent, &skills, prompt)
}

/// A prompt starting with /name invokes skills directly. Their instructions
/// replace the prompt, one user message per skill. A forked skill runs in a
/// subagent, and its answer is the answer.
fn answer(agent: &mut Agent, skills: &Skills, prompt: &str) -> Result<String> {
    let expansion = skills.expand(text::strip(prompt));
    if expansion.skills.is_empty() {
        let mut messages = agent.new_conversation();
        Agent::add_user_message(&mut messages, prompt);
        return agent.run(messages);
    }
    let first = &expansion.skills[0];
    if first.forked {
        return agent.run_subagent(first, &expansion.arguments, 1);
    }
    let mut messages = agent.new_conversation();
    for skill in &expansion.skills {
        Agent::add_user_message(&mut messages, &skill.instructions(&expansion.arguments));
    }
    agent.run(messages)
}
