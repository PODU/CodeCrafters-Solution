import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import { BUILTINS, executablesStartingWith } from "./builtins.ts";
import type { Shell } from "./shell.ts";

const CHARS_TO_ESCAPE = " \t'\"\\$&|<>;()*?#`!";

/**
 * replacement is the new text for line[wordStart, cursor), or undefined if there's
 * nothing to insert. Then choices holds what the user could pick from (empty if nothing matched).
 */
export interface Completion {
  wordStart: number;
  replacement?: string;
  choices: string[];
}

/** Works out which word the cursor is on, reading quotes and escapes on the way. */
class WordUnderCursor {
  earlier: string[] = [];
  text = "";
  start = 0;
  afterRedirection = false;

  constructor(beforeCursor: string) {
    let current = "";
    let quote = "";
    const finishWord = (nextStart: number) => {
      if (current !== "") {
        if (!this.afterRedirection) this.earlier.push(current);
        this.afterRedirection = false;
        current = "";
      }
      this.start = nextStart;
    };
    for (let i = 0; i < beforeCursor.length; i++) {
      const c = beforeCursor[i];
      const hasNext = i + 1 < beforeCursor.length;
      if (quote === "'") {
        if (c === "'") quote = "";
        else current += c;
      } else if (quote === '"') {
        if (c === '"') quote = "";
        else if (c === "\\" && hasNext && '"\\$`'.includes(beforeCursor[i + 1])) current += beforeCursor[++i];
        else current += c;
      } else if (c === "'" || c === '"') {
        quote = c;
      } else if (c === "\\" && hasNext) {
        current += beforeCursor[++i];
      } else if (/\s/.test(c)) {
        finishWord(i + 1);
      } else if (c === "|" || c === "&") {
        finishWord(i + 1);
        this.earlier = []; // a new command starts here
        this.afterRedirection = false;
      } else if (c === ">") {
        finishWord(i + 1);
        this.afterRedirection = true;
      } else {
        current += c;
      }
    }
    this.text = current;
  }

  inCommandPosition(): boolean {
    return this.earlier.length === 0 && !this.afterRedirection;
  }

  command(): string {
    return this.earlier[0] ?? "";
  }

  previous(): string {
    return this.earlier[this.earlier.length - 1] ?? "";
  }
}

export class Completer {
  private readonly shell: Shell;

  constructor(shell: Shell) {
    this.shell = shell;
  }

  complete(line: string, cursor: number): Completion {
    const word = new WordUnderCursor(line.slice(0, cursor));
    if (word.inCommandPosition() && !word.text.includes("/")) {
      const candidates = new Map<string, boolean>();
      for (const name of executablesStartingWith(word.text)) candidates.set(name, false);
      for (const name of BUILTINS) if (name.startsWith(word.text)) candidates.set(name, false);
      return choose(word, "", candidates, true);
    }
    const script = word.afterRedirection ? undefined : this.shell.completionScripts.get(word.command());
    if (script !== undefined && !word.inCommandPosition()) {
      const candidates = new Map<string, boolean>();
      for (const candidate of this.runScript(script, word, line, cursor)) {
        if (candidate.trim() !== "") candidates.set(candidate, false);
      }
      // Scripts answer with exact text, so it goes in as is.
      return choose(word, "", candidates, false);
    }
    return this.completeFilename(word);
  }

  private completeFilename(word: WordUnderCursor): Completion {
    const slash = word.text.lastIndexOf("/");
    const directoryPart = word.text.slice(0, slash + 1);
    const prefix = word.text.slice(slash + 1);
    const home = this.shell.variable("HOME");
    const directory =
      directoryPart.startsWith("~/") && home !== undefined
        ? path.join(home, directoryPart.slice(2))
        : this.shell.resolve(directoryPart);
    const candidates = new Map<string, boolean>();
    try {
      for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
        if (!entry.name.startsWith(prefix)) continue;
        let isDirectory = entry.isDirectory();
        if (entry.isSymbolicLink()) {
          try {
            isDirectory = fs.statSync(path.join(directory, entry.name)).isDirectory();
          } catch {
            isDirectory = false;
          }
        }
        candidates.set(entry.name, isDirectory);
      }
    } catch {
      // an unreadable or missing directory has nothing to offer
    }
    return choose(word, directoryPart, candidates, true);
  }

  private runScript(script: string, word: WordUnderCursor, line: string, cursor: number): string[] {
    // bash's calling convention: the command, the word being completed and the word
    // before it. For `git <TAB>` the word before it is `git` itself.
    const result = spawnSync(script, [word.command(), word.text, word.previous()], {
      cwd: this.shell.cwd,
      env: {
        ...process.env,
        COMP_LINE: line,
        COMP_POINT: String(Buffer.byteLength(line.slice(0, cursor), "utf8")),
      },
      stdio: ["ignore", "pipe", "ignore"],
    });
    if (result.error || !result.stdout) return []; // a broken script offers nothing
    return result.stdout.toString("utf8").split(/\r?\n/);
  }
}

/**
 * The shared rules: one match is completed in full, several are completed as far as
 * they agree, and otherwise the user has a choice to make. candidates maps each name
 * to whether it is a directory.
 */
function choose(word: WordUnderCursor, directoryPart: string, candidates: Map<string, boolean>, escape: boolean): Completion {
  const names = [...candidates.keys()].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  if (names.length === 0) return { wordStart: word.start, choices: [] };
  if (names.length === 1) {
    const ending = candidates.get(names[0]) ? "/" : " ";
    return { wordStart: word.start, replacement: render(directoryPart + names[0], escape) + ending, choices: [] };
  }
  const typed = word.text.slice(directoryPart.length);
  const common = commonPrefix(names[0], names[names.length - 1]);
  if (common.length > typed.length && common.startsWith(typed)) {
    return { wordStart: word.start, replacement: render(directoryPart + common, escape), choices: [] };
  }
  return { wordStart: word.start, choices: names.map((name) => (candidates.get(name) ? name + "/" : name)) };
}

// In sorted order the first and last names differ the most, so what they share,
// everything in between shares too.
function commonPrefix(first: string, last: string): string {
  let length = 0;
  while (length < first.length && length < last.length && first[length] === last[length]) length++;
  return first.slice(0, length);
}

function render(text: string, escape: boolean): string {
  if (!escape) return text;
  let escaped = "";
  for (const c of text) escaped += (CHARS_TO_ESCAPE.includes(c) ? "\\" : "") + c;
  return escaped;
}
