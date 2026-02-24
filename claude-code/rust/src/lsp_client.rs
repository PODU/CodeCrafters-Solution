// Course-supplied transport; pass JSON using your existing JSON library.
// (A line-for-line Rust rendering of the course's Java LSPClient.)
use std::env;
use std::time::Duration;

use anyhow::{Result, anyhow, bail};
use reqwest::blocking::Client;

pub struct LspClient {
    url: String,
    client: Client,
}

impl LspClient {
    pub fn new() -> Result<LspClient> {
        let url = env::var("CODECRAFTERS_LSP_URL").map_err(|_| anyhow!("Run with the course LSP transport"))?;
        let client = Client::builder().timeout(None::<Duration>).build()?;
        Ok(LspClient { url, client })
    }

    pub fn call(&self, action: &str, json: &str) -> Result<String> {
        let response = self
            .client
            .post(format!("{}/{}", self.url, action))
            .timeout(Duration::from_secs(10))
            .header("Content-Type", "application/json")
            .body(json.to_string())
            .send()?;
        let status = response.status().as_u16();
        let body = response.text()?;
        if status != 200 {
            bail!("{body}");
        }
        Ok(body)
    }
}
