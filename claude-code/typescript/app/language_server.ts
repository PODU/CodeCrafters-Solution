import { basename } from "node:path";
import { pathToFileURL } from "node:url";

import { asText, field, isObject, type Json } from "./json.ts";
import { LSPClient } from "./lsp_client.ts";
import { readUtf8 } from "./text.ts";

/** Tracks which documents the server has open (and their versions) on top of LSPClient. */
export class LanguageServer {
  private readonly extensionToLanguage = new Map<string, string>(); // ".py" -> "python"
  private readonly openDocuments = new Map<string, number>(); // uri -> last version sent

  private constructor(
    private readonly client: LSPClient,
    configuration: unknown,
  ) {
    // response.json() only ever produces JSON values.
    const mapping = field(configuration as Json, "extensionToLanguage");
    if (isObject(mapping)) {
      for (const [extension, language] of Object.entries(mapping)) {
        this.extensionToLanguage.set(extension, asText(language));
      }
    }
  }

  static async connectIfAvailable(): Promise<LanguageServer | null> {
    if (process.env.CODECRAFTERS_LSP_URL === undefined) {
      return null;
    }
    const client = new LSPClient();
    const configuration = await client.call("configuration", {});
    return new LanguageServer(client, configuration);
  }

  // line/character are one-based (as the tool advertises); LSP is zero-based.
  // The raw response is returned so the model sees real URIs and ranges.
  async navigate(operation: string, file: string, line: number, character: number): Promise<string> {
    let method: string;
    switch (operation) {
      case "goToDefinition":
        method = "textDocument/definition";
        break;
      case "findReferences":
        method = "textDocument/references";
        break;
      default:
        throw new Error("unknown LSP operation: " + operation);
    }
    if (line < 1 || character < 1) {
      throw new Error("line and character are one-based, so both must be at least 1");
    }
    const uri = await this.ensureOpen(file);

    const params: Record<string, unknown> = {
      textDocument: { uri },
      position: { line: line - 1, character: character - 1 },
    };
    if (method === "textDocument/references") {
      params.context = { includeDeclaration: true };
    }
    return JSON.stringify(await this.client.request(method, params));
  }

  // Keeps the server in sync after a Write so later lookups see the new code.
  async fileWritten(file: string, contents: string): Promise<void> {
    const language = this.languageOf(file);
    if (language === null) {
      return;
    }
    const uri = fileUri(file);
    const version = this.openDocuments.get(uri);
    if (version === undefined) {
      await this.open(uri, language, contents);
      return;
    }
    await this.client.notify("textDocument/didChange", {
      textDocument: { uri, version: version + 1 },
      // full sync: no range
      contentChanges: [{ text: contents }],
    });
    this.openDocuments.set(uri, version + 1);
  }

  private async ensureOpen(file: string): Promise<string> {
    const uri = fileUri(file);
    if (!this.openDocuments.has(uri)) {
      const language = this.languageOf(file);
      if (language === null) {
        throw new Error("the language server doesn't handle " + basename(file));
      }
      await this.open(uri, language, await readUtf8(file));
    }
    return uri;
  }

  private async open(uri: string, language: string, text: string): Promise<void> {
    await this.client.notify("textDocument/didOpen", {
      textDocument: { uri, languageId: language, version: 1, text },
    });
    this.openDocuments.set(uri, 1); // only after the notify went through
  }

  private languageOf(file: string): string | null {
    const name = basename(file);
    const dot = name.lastIndexOf(".");
    return dot < 0 ? null : (this.extensionToLanguage.get(name.substring(dot)) ?? null);
  }
}

const URI_SAFE = /^[A-Za-z0-9\-_.!~*'():@&=+$,;/]$/;

// Matches Java's Path.toUri() on Unix ("file:///work/my%20app/main.py").
export function fileUri(file: string): string {
  if (process.platform === "win32") {
    return pathToFileURL(file).href;
  }
  let uri = "file://";
  for (const byte of Buffer.from(file, "utf8")) {
    const char = String.fromCharCode(byte);
    uri += URI_SAFE.test(char) ? char : "%" + byte.toString(16).toUpperCase().padStart(2, "0");
  }
  return uri;
}
