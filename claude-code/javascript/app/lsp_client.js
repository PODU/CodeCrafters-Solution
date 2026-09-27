// Course-supplied transport; pass JSON using your existing JSON library.
export class LSPClient {
  constructor() {
    this.url = process.env.CODECRAFTERS_LSP_URL;
    if (this.url == null) throw new Error("Run with the course LSP transport");
  }

  async call(action, json) {
    const response = await fetch(this.url + "/" + action, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: json,
      signal: AbortSignal.timeout(10_000),
    });
    const body = await response.text();
    if (response.status !== 200) throw new Error(body);
    return body;
  }
}
