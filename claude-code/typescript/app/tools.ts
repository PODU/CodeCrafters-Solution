import { spawn } from "node:child_process";
import { mkdir, writeFile } from "node:fs/promises";
import { constants } from "node:os";
import { dirname, resolve } from "node:path";

import { asInt, field, type Json, type JsonObject } from "./json.ts";
import type { LanguageServer } from "./language_server.ts";
import { readUtf8 } from "./text.ts";

const BASH_TIMEOUT_SECONDS = 120;
const MAX_OUTPUT = 100_000;

export class Tools {
  constructor(
    private readonly cwd: string,
    private readonly languageServer: LanguageServer | null,
  ) {}

  addSpecifications(tools: JsonObject[]): void {
    const read = addFunction(tools, "Read", "Read and return the contents of a file");
    stringProperty(read, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
    required(read, "file_path");

    const write = addFunction(tools, "Write", "Write content to a file");
    stringProperty(write, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
    stringProperty(write, "content", "The content to write to the file");
    required(write, "file_path", "content");

    const bash = addFunction(tools, "Bash", "Execute a shell command");
    stringProperty(bash, "command", "The command to execute");
    required(bash, "command");

    if (this.languageServer !== null) {
      const lsp = addFunction(tools, "LSP",
        "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.");
      const properties = lsp.properties as JsonObject;
      properties.operation = { type: "string", enum: ["goToDefinition", "findReferences"] };
      stringProperty(lsp, "filePath", "Absolute path, or a path relative to the agent's current working directory.");
      properties.line = { type: "integer", minimum: 1, description: "1-based line number of the symbol." };
      properties.character = {
        type: "integer",
        minimum: 1,
        description: "1-based character offset in UTF-16 code units (same as character count for ASCII).",
      };
      required(lsp, "operation", "filePath", "line", "character");
    }
  }

  // null means "not one of ours"
  async run(name: string, args: Json): Promise<string | null> {
    switch (name.toLowerCase()) {
      case "read":
        return read(this.path(args, "file_path"));
      case "write":
        return this.write(this.path(args, "file_path"), text(args, "content"));
      case "bash":
        return bash(text(args, "command"), this.cwd);
      case "lsp": {
        if (this.languageServer === null) {
          return "Error: no language server is configured";
        }
        const operation = text(args, "operation");
        const file = this.path(args, "filePath");
        return this.languageServer.navigate(operation, file,
          asInt(field(args, "line"), 0), asInt(field(args, "character"), 0));
      }
      default:
        return null;
    }
  }

  private async write(file: string, content: string): Promise<string> {
    await mkdir(dirname(file), { recursive: true });
    await writeFile(file, content, "utf8");
    if (this.languageServer !== null) {
      await this.languageServer.fileWritten(file, content);
    }
    return "Wrote " + Buffer.byteLength(content, "utf8") + " bytes to " + file;
  }

  private path(args: Json, name: string): string {
    return resolve(this.cwd, text(args, name));
  }
}

// Returns the (empty) parameters schema for the caller to fill in.
export function addFunction(tools: JsonObject[], name: string, description: string): JsonObject {
  const parameters: JsonObject = { type: "object", properties: {} };
  tools.push({ type: "function", function: { name, description, parameters } });
  return parameters;
}

export function stringProperty(parameters: JsonObject, name: string, description: string): void {
  (parameters.properties as JsonObject)[name] = { type: "string", description };
}

export function required(parameters: JsonObject, ...names: string[]): void {
  parameters.required = names;
}

// Non-string arguments come back as JSON text.
export function text(args: Json, name: string): string {
  const value = field(args, name);
  if (value === undefined || value === null) {
    throw new Error("missing required argument: " + name);
  }
  return typeof value === "string" ? value : JSON.stringify(value);
}

async function read(file: string): Promise<string> {
  try {
    return await readUtf8(file);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return "Error: file not found: " + file;
    }
    throw error;
  }
}

async function bash(command: string, cwd: string): Promise<string> {
  // One shared pipe for stdout+stderr keeps the interleaving exact; the outer
  // bash just sets up 2>&1 and execs. stdin is /dev/null so nothing blocks on it.
  const child = spawn("bash", ["-c", 'exec bash -c "$1" 2>&1', "bash", command], {
    cwd,
    stdio: ["ignore", "pipe", "ignore"],
  });
  const chunks: Buffer[] = [];
  child.stdout.on("data", (chunk: Buffer) => chunks.push(chunk));
  const outputClosed = new Promise<void>((done) => child.stdout.on("close", () => done()));
  const exited = new Promise<number>((done, fail) => {
    child.on("error", fail);
    child.on("exit", (code, signal) => done(code ?? 128 + (signal === null ? 0 : constants.signals[signal])));
  });

  let timer: NodeJS.Timeout | undefined;
  const timedOut = new Promise<"timeout">((done) => {
    timer = setTimeout(() => done("timeout"), BASH_TIMEOUT_SECONDS * 1000);
  });
  const exitCode = await Promise.race([exited, timedOut]).finally(() => clearTimeout(timer));

  if (exitCode === "timeout") {
    child.kill("SIGKILL");
    // A background process can hold the pipe open. Wait at most a second, and
    // return nothing rather than a partial read.
    const closed = await Promise.race([outputClosed.then(() => true), delay(1000).then(() => false)]);
    const output = closed ? Buffer.concat(chunks).toString("utf8") : "";
    return truncate(output) + "\nError: command timed out after " + BASH_TIMEOUT_SECONDS + " seconds";
  }
  await outputClosed;
  const result = truncate(Buffer.concat(chunks).toString("utf8"));
  return exitCode === 0
    ? result
    : result + (result.length === 0 || result.endsWith("\n") ? "" : "\n") + "Exit code: " + exitCode;
}

function truncate(output: string): string {
  if (output.length <= MAX_OUTPUT) {
    return output;
  }
  return output.substring(0, MAX_OUTPUT) + "\n... (output truncated, " + (output.length - MAX_OUTPUT) + " more characters)";
}

function delay(ms: number): Promise<void> {
  return new Promise((done) => setTimeout(done, ms));
}
