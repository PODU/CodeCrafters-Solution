import { field, isObject, type Json, type JsonObject } from "./json.ts";

export const MODEL = "anthropic/claude-haiku-4.5";
const ATTEMPTS = 3;
const REQUEST_TIMEOUT_MS = 3 * 60 * 1000;

/**
 * OpenAI-compatible chat completions (OpenRouter by default).
 * https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
 */
export class ChatClient {
  private readonly endpoint: string;

  constructor(
    baseUrl: string,
    private readonly apiKey: string,
  ) {
    this.endpoint = baseUrl.replace(/\/+$/, "") + "/chat/completions";
  }

  async complete(messages: JsonObject[], tools: JsonObject[]): Promise<JsonObject> {
    const body: JsonObject = { model: MODEL, messages };
    if (tools.length > 0) {
      body.tools = tools;
    }
    const payload = JSON.stringify(body);

    let lastError: Error | undefined;
    for (let attempt = 1; attempt <= ATTEMPTS; attempt++) {
      const { status, text } = await this.send(payload);
      // Only retry rate limits and server errors.
      if (status === 429 || status >= 500) {
        lastError = new Error("model request failed with HTTP " + status + ": " + text);
        await new Promise((done) => setTimeout(done, 1000 * attempt));
        continue;
      }
      if (status !== 200) {
        throw new Error("model request failed with HTTP " + status + ": " + text);
      }
      const reply: Json | undefined = text.trim() === "" ? undefined : (JSON.parse(text) as Json);
      // OpenRouter can report an error inside a 200 response.
      const error = field(reply, "error");
      if (error !== undefined && error !== null) {
        throw new Error("model returned an error: " + JSON.stringify(error));
      }
      const choices = field(reply, "choices");
      if (!Array.isArray(choices) || choices.length === 0) {
        throw new Error("model response has no choices: " + text);
      }
      const message = field(choices[0], "message");
      return isObject(message) ? message : {};
    }
    throw lastError!;
  }

  private async send(payload: string): Promise<{ status: number; text: string }> {
    try {
      const response = await fetch(this.endpoint, {
        method: "POST",
        headers: { Authorization: "Bearer " + this.apiKey, "Content-Type": "application/json" },
        body: payload,
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      return { status: response.status, text: await response.text() };
    } catch (error) {
      if (error instanceof Error && error.name === "TimeoutError") {
        throw new Error("request timed out");
      }
      throw error;
    }
  }
}
