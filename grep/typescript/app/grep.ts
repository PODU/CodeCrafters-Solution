import fs from "node:fs";
import tty from "node:tty";
import type { Regex } from "./regex.ts";

const HIGHLIGHT_START = "\x1b[01;31m";
const HIGHLIGHT_END = "\x1b[m";
const NEWLINE = Buffer.from("\n");

export interface Options {
  onlyMatching: boolean;
  recursive: boolean;
  color: "always" | "never" | "auto";
}

/** Runs a compiled pattern over stdin or files and prints what grep would. */
export class Grep {
  private readonly regex: Regex;
  private readonly options: Options;
  private readonly highlight: boolean;
  private out: Buffer[] = [];
  private anyMatched = false;
  private anyErrors = false;

  constructor(regex: Regex, options: Options) {
    this.regex = regex;
    this.options = options;
    this.highlight = options.color === "always" || (options.color === "auto" && tty.isatty(1));
  }

  /** Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 on errors. */
  run(files: string[]): number {
    if (files.length === 0 && this.options.recursive) {
      this.walk(".", "");
    } else if (files.length === 0) {
      this.search(fs.readFileSync(0), null);
    } else {
      const showNames = files.length > 1;
      for (const name of files) {
        if (isDirectory(name)) {
          if (this.options.recursive) {
            // A trailing slash is dropped, so dir/ gives dir/fruits.txt.
            this.walk(name, trimTrailingSlashes(name) + "/");
          } else {
            this.error(`${name}: Is a directory`);
          }
        } else {
          this.searchFile(name, name, showNames);
        }
      }
    }
    this.flush();
    if (this.anyErrors) return 2;
    return this.anyMatched ? 0 : 1;
  }

  /** Depth first, in name order. With -r every match gets its file's path in front. */
  private walk(directory: string, prefix: string): void {
    let entries: string[];
    try {
      entries = fs.readdirSync(directory).sort(byCodeUnits);
    } catch (e) {
      this.error(`${trimTrailingSlashes(prefix) || directory}: ${describe(e)}`);
      return;
    }
    for (const entry of entries) {
      const path = `${directory}/${entry}`;
      const name = prefix + entry;
      let stat: fs.Stats;
      try {
        stat = fs.statSync(path);
      } catch {
        continue; // e.g. a dangling symlink
      }
      if (stat.isDirectory()) {
        this.walk(path, name + "/");
      } else if (stat.isFile()) {
        this.searchFile(path, name, true);
      }
    }
  }

  private searchFile(path: string, name: string, showName: boolean): void {
    let content: Buffer;
    try {
      content = fs.readFileSync(path);
    } catch (e) {
      this.error(`${name}: ${describe(e)}`);
      return;
    }
    this.search(content, showName ? name : null);
  }

  private search(content: Buffer, fileName: string | null): void {
    const prefix = fileName === null ? null : Buffer.from(fileName + ":");
    for (const raw of splitLines(content)) {
      const line = codePoints(raw);
      if (this.regex.find(line) === null) continue;
      this.anyMatched = true;

      // grep ends lines with \n everywhere.
      if (this.options.onlyMatching) {
        for (const [start, end] of this.matchesIn(line)) {
          this.emit(prefix, Buffer.from(this.paint(line, start, end)));
        }
      } else if (this.highlight) {
        this.emit(prefix, Buffer.from(this.highlightMatches(line)));
      } else {
        this.emit(prefix, raw); // the line exactly as it came in
      }
    }
  }

  private emit(prefix: Buffer | null, text: Buffer): void {
    if (prefix !== null) this.out.push(prefix);
    this.out.push(text, NEWLINE);
  }

  /**
   * Every non-overlapping match in the line, left to right. Empty matches are
   * skipped, since there's nothing in them to print or colour.
   */
  private matchesIn(line: number[]): Array<[number, number]> {
    const matches: Array<[number, number]> = [];
    let from = 0;
    while (from <= line.length) {
      const match = this.regex.find(line, from);
      if (match === null) break;
      if (match[0] === match[1]) {
        from = match[0] + 1;
      } else {
        matches.push(match);
        from = match[1];
      }
    }
    return matches;
  }

  private highlightMatches(line: number[]): string {
    let result = "";
    let written = 0;
    for (const [start, end] of this.matchesIn(line)) {
      result += fromCodePoints(line, written, start) + this.paint(line, start, end);
      written = end;
    }
    return result + fromCodePoints(line, written, line.length);
  }

  private paint(line: number[], start: number, end: number): string {
    const text = fromCodePoints(line, start, end);
    return this.highlight ? HIGHLIGHT_START + text + HIGHLIGHT_END : text;
  }

  private flush(): void {
    if (this.out.length > 0) {
      writeAll(1, Buffer.concat(this.out));
      this.out = [];
    }
  }

  private error(message: string): void {
    this.flush();
    writeAll(2, Buffer.from(`grep: ${message}\n`));
    this.anyErrors = true;
  }
}

/** Lines split on \n. A trailing newline ends the last line rather than starting a new one. */
function splitLines(content: Buffer): Buffer[] {
  const lines: Buffer[] = [];
  let start = 0;
  let newline: number;
  while ((newline = content.indexOf(0x0a, start)) >= 0) {
    lines.push(content.subarray(start, newline));
    start = newline + 1;
  }
  // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
  if (start < content.length || content.length === 0) lines.push(content.subarray(start));
  return lines;
}

const decoder = new TextDecoder("utf-8");

function codePoints(raw: Buffer): number[] {
  return Array.from(decoder.decode(raw), (ch) => ch.codePointAt(0)!);
}

function fromCodePoints(points: number[], start: number, end: number): string {
  let text = "";
  for (let i = start; i < end; i += 4096) {
    text += String.fromCodePoint(...points.slice(i, Math.min(end, i + 4096)));
  }
  return text;
}

function isDirectory(path: string): boolean {
  try {
    return fs.statSync(path).isDirectory();
  } catch {
    return false;
  }
}

function trimTrailingSlashes(path: string): string {
  let end = path.length;
  while (end > 0 && path[end - 1] === "/") end--;
  return path.slice(0, end);
}

function byCodeUnits(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

function describe(e: unknown): string {
  const code = (e as NodeJS.ErrnoException).code;
  if (code === "ENOENT") return "No such file or directory";
  if (code === "EACCES") return "Permission denied";
  if (code === "EISDIR") return "Is a directory";
  return e instanceof Error ? e.message : String(e);
}

/** fs.writeSync can write less than asked, or hit EAGAIN on a non-blocking pipe. */
function writeAll(fd: number, data: Buffer): void {
  let offset = 0;
  while (offset < data.length) {
    try {
      offset += fs.writeSync(fd, data, offset);
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code !== "EAGAIN") throw e;
    }
  }
}
