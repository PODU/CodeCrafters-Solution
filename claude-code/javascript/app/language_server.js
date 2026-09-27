import path from "node:path";

import { asText, isObject, path as field } from "./json.js";
import { LSPClient } from "./lsp_client.js";
import { readUtf8 } from "./strings.js";

/**
 * Code navigation through the course's language server, using the supplied
 * LSPClient for transport. This class owns the document messages: which files
 * the server has open, and at which version.
 */
export class LanguageServer {
  constructor(client, configuration) {
    this.client = client;
    /** ".py" -> "python", from the server's configuration. */
    this.extensionToLanguage = new Map();
    /** The version last sent for each open document, keyed by URI. */
    this.openDocuments = new Map();
    const mapping = field(configuration, "extensionToLanguage");
    if (isObject(mapping)) {
      for (const [extension, language] of Object.entries(mapping)) {
        this.extensionToLanguage.set(extension, asText(language));
      }
    }
  }

  /** Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise returns null. */
  static async connectIfAvailable() {
    if (process.env.CODECRAFTERS_LSP_URL === undefined) {
      return null;
    }
    const client = new LSPClient();
    const configuration = JSON.parse(await client.call("configuration", "{}"));
    return new LanguageServer(client, configuration);
  }

  /**
   * Runs a definition or references lookup. line and character are one-based,
   * as the tool advertises them; the protocol counts from zero. The server's
   * answer is returned as it came, so the model sees the real URIs and ranges.
   */
  async navigate(operation, file, line, character) {
    let method;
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

    const params = {
      textDocument: { uri },
      position: { line: line - 1, character: character - 1 },
    };
    if (method === "textDocument/references") {
      // Include the definition itself, so the model sees every place that names the symbol.
      params.context = { includeDeclaration: true };
    }
    return this.client.call("request", message(method, params));
  }

  /**
   * Tells the server a file changed on disk after a Write, so later lookups see
   * the new code. Open documents get didChange with the next version; others are
   * opened now with their new contents. Files the server doesn't handle are skipped.
   */
  async fileWritten(file, contents) {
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
    const params = {
      textDocument: { uri, version: version + 1 },
      // Full synchronization: the whole new text, with no range.
      contentChanges: [{ text: contents }],
    };
    await this.client.call("notify", message("textDocument/didChange", params));
    this.openDocuments.set(uri, version + 1);
  }

  /** Sends didOpen with the file's current contents unless the server already has it. Returns its URI. */
  async ensureOpen(file) {
    const uri = fileUri(file);
    if (!this.openDocuments.has(uri)) {
      const language = this.languageOf(file);
      if (language === null) {
        throw new Error("the language server doesn't handle " + path.basename(file));
      }
      await this.open(uri, language, readUtf8(file));
    }
    return uri;
  }

  async open(uri, language, text) {
    const params = {
      textDocument: { uri, languageId: language, version: 1, text },
    };
    await this.client.call("notify", message("textDocument/didOpen", params));
    this.openDocuments.set(uri, 1); // only once the server has really received it
  }

  languageOf(file) {
    const name = path.basename(file);
    const dot = name.lastIndexOf(".");
    return dot < 0 ? null : (this.extensionToLanguage.get(name.substring(dot)) ?? null);
  }
}

function message(method, params) {
  return JSON.stringify({ method, params });
}

// Characters a file URI path keeps as they are: RFC 2396 "pchar", plus ";" and "/".
const URI_PATH_SAFE = /[A-Za-z0-9\-_.!~*'():@&=+$,;/]/;

/**
 * The file's URI as Java's Path.toUri() spells it, e.g. file:///src/main.py.
 * Anything outside the path characters is percent-encoded as UTF-8 bytes.
 */
export function fileUri(file) {
  const windows = process.platform === "win32";
  const absolute = path.resolve(file);
  const spelled = windows ? "/" + absolute.replaceAll("\\", "/") : absolute;
  let encoded = "";
  for (const c of spelled) {
    if (URI_PATH_SAFE.test(c) || (windows && c.codePointAt(0) > 0x7f)) {
      encoded += c;
    } else {
      for (const byte of Buffer.from(c, "utf8")) {
        encoded += "%" + byte.toString(16).toUpperCase().padStart(2, "0");
      }
    }
  }
  return "file://" + encoded;
}
