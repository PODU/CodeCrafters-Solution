import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

import { asInt, path as field, text } from "./json.js";
import { readUtf8 } from "./strings.js";

const BASH_TIMEOUT_SECONDS = 120;
const MAX_OUTPUT = 100_000;

const PATH_DESCRIPTION = "Absolute path, or a path relative to the agent's current working directory.";

/** The file and shell tools: their specifications for the model, and what they do when called. */
export class Tools {
  /**
   * @param {string} workingDirectory
   * @param {import("./language_server.js").LanguageServer | null} languageServer null when there's no server to keep in sync
   */
  constructor(workingDirectory, languageServer) {
    this.workingDirectory = workingDirectory;
    this.languageServer = languageServer;
  }

  specifications() {
    const tools = [
      functionSpec(
        "Read",
        "Read and return the contents of a file",
        { file_path: stringProperty(PATH_DESCRIPTION) },
        ["file_path"],
      ),
      functionSpec(
        "Write",
        "Write content to a file",
        {
          file_path: stringProperty(PATH_DESCRIPTION),
          content: stringProperty("The content to write to the file"),
        },
        ["file_path", "content"],
      ),
      functionSpec(
        "Bash",
        "Execute a shell command",
        { command: stringProperty("The command to execute") },
        ["command"],
      ),
    ];
    if (this.languageServer !== null) {
      tools.push(
        functionSpec(
          "LSP",
          "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.",
          {
            operation: { type: "string", enum: ["goToDefinition", "findReferences"] },
            filePath: stringProperty(PATH_DESCRIPTION),
            line: {
              type: "integer",
              minimum: 1,
              description: "1-based line number of the symbol.",
            },
            character: {
              type: "integer",
              minimum: 1,
              description: "1-based character offset in UTF-16 code units (same as character count for ASCII).",
            },
          },
          ["operation", "filePath", "line", "character"],
        ),
      );
    }
    return tools;
  }

  /** Runs one of this class's tools, or returns null if the name isn't one of them. */
  async run(name, args) {
    switch (name.toLowerCase()) {
      case "read":
        return this.read(this.path(args, "file_path"));
      case "write":
        return this.write(this.path(args, "file_path"), text(args, "content"));
      case "bash":
        return this.bash(text(args, "command"));
      case "lsp": {
        if (this.languageServer === null) {
          return "Error: no language server is configured";
        }
        return this.languageServer.navigate(
          text(args, "operation"),
          this.path(args, "filePath"),
          asInt(field(args, "line"), 0),
          asInt(field(args, "character"), 0),
        );
      }
      default:
        return null;
    }
  }

  /** The contents exactly as they are, so the model can quote them. */
  read(file) {
    try {
      return readUtf8(file);
    } catch (e) {
      if (e.code === "ENOENT") {
        return "Error: file not found: " + file;
      }
      throw e;
    }
  }

  async write(file, content) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, content, "utf8");
    // The file is saved first, so the server is told about what's really on disk.
    if (this.languageServer !== null) {
      await this.languageServer.fileWritten(file, content);
    }
    return "Wrote " + Buffer.byteLength(content, "utf8") + " bytes to " + file;
  }

  /** Runs the command with bash in the working directory. stdout and stderr come back together. */
  bash(command) {
    return new Promise((resolve, reject) => {
      // stdout and stderr share one pipe, so their output keeps the order it was
      // written in. A wrapper shell points stderr at stdout and then execs
      // `bash -c <command>` in its place, so the command runs exactly as
      // `bash -c` would run it.
      const child = spawn("bash", ["-c", 'exec "$0" "$@" 2>&1', "bash", "-c", command], {
        cwd: this.workingDirectory,
        stdio: ["ignore", "pipe", "pipe"], // commands can't wait on our stdin
        windowsHide: true,
      });
      const chunks = [];
      child.stdout.on("data", (chunk) => chunks.push(chunk));
      child.stderr.on("data", (chunk) => chunks.push(chunk));
      const output = () => Buffer.concat(chunks).toString("utf8");

      let settled = false;
      let timedOut = false;
      const settle = (finish) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          finish();
        }
      };

      const timer = setTimeout(() => {
        timedOut = true;
        child.kill("SIGKILL");
        // Give the pipes a moment to drain, then stop waiting on them: a
        // background process the command started may still hold them open.
        const finish = () =>
          settle(() => {
            child.stdout.destroy();
            child.stderr.destroy();
            resolve(truncate(output()) + "\nError: command timed out after " + BASH_TIMEOUT_SECONDS + " seconds");
          });
        const grace = setTimeout(finish, 1000);
        child.once("close", () => {
          clearTimeout(grace);
          finish();
        });
      }, BASH_TIMEOUT_SECONDS * 1000);

      // The time limit is on the command itself. Once it exits, all of its output is read.
      child.once("exit", () => clearTimeout(timer));
      child.once("error", (error) => settle(() => reject(error)));
      child.once("close", (code, signal) => {
        if (timedOut) {
          return; // the timeout above reports this run
        }
        settle(() => {
          const result = truncate(output());
          const exitCode = code ?? 128 + (os.constants.signals[signal] ?? 0);
          resolve(
            exitCode === 0
              ? result
              : result + (result.length === 0 || result.endsWith("\n") ? "" : "\n") + "Exit code: " + exitCode,
          );
        });
      });
    });
  }

  path(args, name) {
    return path.resolve(this.workingDirectory, text(args, name));
  }
}

/** {"type": "function", "function": {...}} with an object schema for its parameters. */
export function functionSpec(name, description, properties, required) {
  return {
    type: "function",
    function: {
      name,
      description,
      parameters: { type: "object", properties, required },
    },
  };
}

export function stringProperty(description) {
  return { type: "string", description };
}

function truncate(output) {
  if (output.length <= MAX_OUTPUT) {
    return output;
  }
  return (
    output.substring(0, MAX_OUTPUT) +
    "\n... (output truncated, " + (output.length - MAX_OUTPUT) + " more characters)"
  );
}
