//! Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
//! https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion

use std::thread;
use std::time::Duration;

use anyhow::{Result, anyhow, bail};
use reqwest::blocking::Client;
use serde::Serialize;
use serde_json::Value;

pub const MODEL: &str = "anthropic/claude-haiku-4.5";
const ATTEMPTS: u64 = 3;

pub struct ChatClient {
    http: Client,
    endpoint: String,
    api_key: String,
}

#[derive(Serialize)]
struct RequestBody<'a> {
    model: &'a str,
    messages: &'a [Value],
    #[serde(skip_serializing_if = "no_tools")]
    tools: &'a [Value],
}

fn no_tools(tools: &&[Value]) -> bool {
    tools.is_empty()
}

impl ChatClient {
    pub fn new(base_url: &str, api_key: &str) -> Result<ChatClient> {
        let http = Client::builder()
            .connect_timeout(Duration::from_secs(20))
            .timeout(None::<Duration>) // each request sets its own timeout
            .build()?;
        Ok(ChatClient {
            http,
            endpoint: format!("{}/chat/completions", base_url.trim_end_matches('/')),
            api_key: api_key.to_string(),
        })
    }

    pub fn complete(&self, messages: &[Value], tools: &[Value]) -> Result<Value> {
        let body = serde_json::to_string(&RequestBody {
            model: MODEL,
            messages,
            tools,
        })?;

        let mut last_failure = None;
        for attempt in 1..=ATTEMPTS {
            let response = self
                .http
                .post(&self.endpoint)
                .timeout(Duration::from_secs(3 * 60))
                .header("Authorization", format!("Bearer {}", self.api_key))
                .header("Content-Type", "application/json")
                .body(body.clone())
                .send()?;
            let status = response.status().as_u16();
            let text = response.text()?;
            // Rate limits and server hiccups are worth another try. Anything else is our mistake.
            if status == 429 || status >= 500 {
                last_failure = Some(anyhow!("model request failed with HTTP {status}: {text}"));
                thread::sleep(Duration::from_millis(1000 * attempt));
                continue;
            }
            if status != 200 {
                bail!("model request failed with HTTP {status}: {text}");
            }
            let reply: Value = serde_json::from_str(&text)?;
            // OpenRouter can report an error inside a 200 response.
            if let Some(error) = reply.get("error").filter(|e| !e.is_null()) {
                bail!("model returned an error: {error}");
            }
            let Some(first) = reply
                .get("choices")
                .and_then(Value::as_array)
                .and_then(|choices| choices.first())
            else {
                bail!("model response has no choices: {text}");
            };
            return Ok(first.get("message").cloned().unwrap_or(Value::Null));
        }
        Err(last_failure.unwrap_or_else(|| anyhow!("model request failed")))
    }
}
