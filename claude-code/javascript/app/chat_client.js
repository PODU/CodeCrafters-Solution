import { isObject, path } from "./json.js";

export const MODEL = "anthropic/claude-haiku-4.5";
const ATTEMPTS = 3;
const REQUEST_TIMEOUT_MS = 3 * 60 * 1000;

/**
 * Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
 * https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
 */
export class ChatClient {
  constructor(baseUrl, apiKey) {
    this.endpoint = baseUrl.replace(/\/+$/, "") + "/chat/completions";
    this.apiKey = apiKey;
  }

  /** Sends the conversation so far and returns the assistant's next message. */
  async complete(messages, tools) {
    const body = { model: MODEL, messages };
    if (tools.length > 0) {
      body.tools = tools;
    }
    const payload = JSON.stringify(body);

    let lastFailure = null;
    for (let attempt = 1; attempt <= ATTEMPTS; attempt++) {
      const { status, text } = await this.post(payload);
      // Rate limits and server hiccups are worth another try. Anything else is our mistake.
      if (status === 429 || status >= 500) {
        lastFailure = new Error("model request failed with HTTP " + status + ": " + text);
        await sleep(1000 * attempt);
        continue;
      }
      if (status !== 200) {
        throw new Error("model request failed with HTTP " + status + ": " + text);
      }
      const reply = text.trim() === "" ? undefined : JSON.parse(text);
      // OpenRouter can report an error inside a 200 response.
      const error = path(reply, "error");
      if (error !== undefined && error !== null) {
        throw new Error("model returned an error: " + JSON.stringify(error));
      }
      const choices = path(reply, "choices");
      if (!Array.isArray(choices) || choices.length === 0) {
        throw new Error("model response has no choices: " + text);
      }
      const message = path(choices[0], "message");
      return isObject(message) ? message : {};
    }
    throw lastFailure;
  }

  async post(payload) {
    try {
      const response = await fetch(this.endpoint, {
        method: "POST",
        headers: {
          Authorization: "Bearer " + this.apiKey,
          "Content-Type": "application/json",
        },
        body: payload,
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      return { status: response.status, text: await response.text() };
    } catch (e) {
      if (e?.name === "TimeoutError") {
        throw new Error("request timed out");
      }
      // fetch says only "fetch failed"; the reason is in its cause.
      const cause = e?.cause;
      if (cause) {
        throw new Error(e.message + ": " + (cause.message || cause.code || String(cause)));
      }
      throw e;
    }
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
