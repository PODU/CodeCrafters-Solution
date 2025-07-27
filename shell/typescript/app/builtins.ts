import * as fs from "node:fs";
import * as path from "node:path";
import { isValidName } from "./parser.ts";
import type { Output } from "./output.ts";
import type { Shell } from "./shell.ts";

export const BUILTINS = new Set(["cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"]);

/** Thrown by the exit builtin and caught by the main loop. */
export class ExitRequest {
  readonly status: number;

  constructor(status: number) {
    this.status = status;
  }
}

function pathDirectories(): string[] {
  return (process.env.PATH ?? "").split(path.delimiter).filter((dir) => dir !== "");
}

export function isExecutableFile(file: string): boolean {
  try {
    if (!fs.statSync(file).isFile()) return false;
    fs.accessSync(file, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export function findExecutable(name: string): string | undefined {
  for (const dir of pathDirectories()) {
    const candidate = path.join(dir, name);
    if (isExecutableFile(candidate)) return candidate;
  }
  return undefined;
}

export function executablesStartingWith(prefix: string): string[] {
  const names: string[] = [];
  for (const dir of pathDirectories()) {
    let entries: string[];
    try {
      entries = fs.readdirSync(dir);
    } catch {
      continue; // PATH often lists directories that don't exist
    }
    for (const entry of entries) {
      if (entry.startsWith(prefix) && isExecutableFile(path.join(dir, entry))) names.push(entry);
    }
  }
  return names;
}

const escapeForDoubleQuotes = (value: string) => value.replace(/[\\"$`]/g, "\\$&");

export class Builtins {
  private readonly shell: Shell;

  constructor(shell: Shell) {
    this.shell = shell;
  }

  /** Where running name would land: a PATH search, unless it contains a slash. */
  locate(name: string): string | undefined {
    if (!name.includes("/")) return findExecutable(name);
    const file = this.shell.resolve(name);
    return isExecutableFile(file) ? file : undefined;
  }

  run(argv: string[], out: Output, err: Output): void {
    const args = argv.slice(1);
    switch (argv[0]) {
      case "echo":
        out.write(args.join(" ") + "\n");
        break;
      case "exit": {
        const status = args.length === 0 ? 0 : /^-?\d+$/.test(args[0]) ? Number(args[0]) : 2;
        throw new ExitRequest(status);
      }
      case "pwd":
        out.write(this.shell.cwd + "\n");
        break;
      case "cd":
        this.cd(args, err);
        break;
      case "type":
        this.typeBuiltin(args, out, err);
        break;
      case "history":
        this.history(args, out, err);
        break;
      case "jobs":
        this.shell.jobs.report(out, true);
        break;
      case "complete":
        this.complete(args, out, err);
        break;
      case "declare":
        this.declareBuiltin(args, out, err);
        break;
    }
  }

  private typeBuiltin(names: string[], out: Output, err: Output): void {
    for (const name of names) {
      const location = BUILTINS.has(name) ? undefined : this.locate(name);
      if (BUILTINS.has(name)) out.write(`${name} is a shell builtin\n`);
      else if (location !== undefined) out.write(`${name} is ${location}\n`);
      else err.write(`${name}: not found\n`);
    }
  }

  private cd(args: string[], err: Output): void {
    const target = args.length > 0 ? args[0] : this.shell.variable("HOME");
    if (target === undefined) {
      err.write("cd: HOME not set\n");
      return;
    }
    // path.resolve normalises without following symlinks, so pwd shows the path
    // the user went through.
    const directory = this.shell.resolve(target);
    let stat: fs.Stats | undefined;
    try {
      stat = fs.statSync(directory);
    } catch {
      stat = undefined;
    }
    if (stat?.isDirectory()) this.shell.changeDirectory(directory);
    else if (stat) err.write(`cd: ${target}: Not a directory\n`);
    else err.write(`cd: ${target}: No such file or directory\n`);
  }

  private history(args: string[], out: Output, err: Output): void {
    const history = this.shell.history;
    if (args.length === 0) {
      out.write(history.format(history.entries.length));
      return;
    }
    const option = args[0];
    if (option === "-r" || option === "-w" || option === "-a") {
      const file = args.length > 1 ? args[1] : process.env.HISTFILE;
      if (file === undefined) {
        err.write(`history: ${option}: needs a file name\n`);
        return;
      }
      const resolved = this.shell.resolve(file);
      try {
        if (option === "-r") history.readFrom(resolved);
        else if (option === "-w") history.writeTo(resolved);
        else history.appendUnsavedTo(resolved);
      } catch (e) {
        const code = (e as NodeJS.ErrnoException).code;
        err.write(`history: ${file}: ${code === "ENOENT" ? "No such file or directory" : (e as Error).message}\n`);
      }
    } else if (option === "-c") {
      history.clear();
    } else if (/^\d+$/.test(option)) {
      out.write(history.format(Number(option)));
    } else {
      err.write(`history: ${option}: numeric argument required\n`);
    }
  }

  private complete(args: string[], out: Output, err: Output): void {
    const scripts = this.shell.completionScripts;
    const option = args.length > 0 ? args[0] : "-p";
    const names = args.slice(1);
    if (option === "-C") {
      if (names.length < 2) {
        err.write("complete: usage: complete -C script name [name ...]\n");
        return;
      }
      for (const name of names.slice(1)) scripts.set(name, names[0]);
    } else if (option === "-r") {
      if (names.length === 0) scripts.clear();
      for (const name of names) scripts.delete(name);
    } else if (option === "-p") {
      for (const name of names.length > 0 ? names : [...scripts.keys()].sort()) {
        const script = scripts.get(name);
        if (script === undefined) err.write(`complete: ${name}: no completion specification\n`);
        else out.write(`complete -C '${script}' ${name}\n`);
      }
    } else {
      err.write(`complete: ${option}: invalid option\n`);
    }
  }

  private declareBuiltin(args: string[], out: Output, err: Output): void {
    const variables = this.shell.variables;
    if (args.length === 0 || (args.length === 1 && args[0] === "-p")) {
      for (const name of [...variables.keys()].sort()) this.describe(name, out, err);
    } else if (args[0] === "-p") {
      for (const name of args.slice(1)) this.describe(name, out, err);
    } else {
      for (const assignment of args) {
        const equals = assignment.indexOf("=");
        const name = equals < 0 ? assignment : assignment.slice(0, equals);
        if (!isValidName(name)) err.write(`declare: \`${assignment}': not a valid identifier\n`);
        else if (equals >= 0) variables.set(name, assignment.slice(equals + 1));
        else if (!variables.has(name)) variables.set(name, null); // declared, no value yet
      }
    }
  }

  private describe(name: string, out: Output, err: Output): void {
    const variables = this.shell.variables;
    const env = process.env[name];
    if (variables.has(name)) {
      const value = variables.get(name);
      out.write(`declare -- ${name}${value == null ? "" : `="${escapeForDoubleQuotes(value)}"`}\n`);
    } else if (env !== undefined) {
      out.write(`declare -x ${name}="${escapeForDoubleQuotes(env)}"\n`);
    } else {
      err.write(`declare: ${name}: not found\n`);
    }
  }
}
