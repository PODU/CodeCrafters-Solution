const fs = require("node:fs");

const HIGHLIGHT_START = "\x1b[01;31m";
const HIGHLIGHT_END = "\x1b[m";
const NEWLINE = Buffer.from("\n");

/**
 * Runs a compiled pattern over stdin or files and collects what grep would print.
 * Output and error messages are gathered in order as { fd, data } chunks, so the
 * caller decides how to write them.
 */
class Grep {
  /** options: { onlyMatching, recursive, highlight } */
  constructor(regex, options) {
    this.regex = regex;
    this.options = options;
    this.highlight = options.highlight;
    this.chunks = [];
    this.anyMatched = false;
    this.anyErrors = false;
  }

  // Exit code: 0 if something matched, 1 if nothing did, 2 on errors.
  run(files) {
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
    if (this.anyErrors) return 2;
    return this.anyMatched ? 0 : 1;
  }

  /** Depth first, in name order. With -r every match gets its file's path in front. */
  walk(directory, prefix) {
    let entries;
    try {
      entries = fs.readdirSync(directory).sort(byCodeUnits);
    } catch (e) {
      this.error(`${trimTrailingSlashes(prefix) || directory}: ${describe(e)}`);
      return;
    }
    for (const entry of entries) {
      const path = `${directory}/${entry}`;
      const name = prefix + entry;
      let stat;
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

  searchFile(path, name, showName) {
    let content;
    try {
      content = fs.readFileSync(path);
    } catch (e) {
      this.error(`${name}: ${describe(e)}`);
      return;
    }
    this.search(content, showName ? name : null);
  }

  search(content, fileName) {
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

  emit(prefix, text) {
    if (prefix !== null) this.chunks.push({ fd: 1, data: prefix });
    this.chunks.push({ fd: 1, data: text }, { fd: 1, data: NEWLINE });
  }

  /**
   * Every non-overlapping match in the line, left to right. Empty matches are
   * skipped, since there's nothing in them to print or colour.
   */
  matchesIn(line) {
    const matches = [];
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

  highlightMatches(line) {
    let result = "";
    let written = 0;
    for (const [start, end] of this.matchesIn(line)) {
      result += fromCodePoints(line, written, start) + this.paint(line, start, end);
      written = end;
    }
    return result + fromCodePoints(line, written, line.length);
  }

  paint(line, start, end) {
    const text = fromCodePoints(line, start, end);
    return this.highlight ? HIGHLIGHT_START + text + HIGHLIGHT_END : text;
  }

  error(message) {
    this.chunks.push({ fd: 2, data: Buffer.from(`grep: ${message}\n`) });
    this.anyErrors = true;
  }
}

/** Lines split on \n. A trailing newline ends the last line rather than starting a new one. */
function splitLines(content) {
  const lines = [];
  let start = 0;
  let newline;
  while ((newline = content.indexOf(0x0a, start)) >= 0) {
    lines.push(content.subarray(start, newline));
    start = newline + 1;
  }
  // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
  if (start < content.length || content.length === 0) lines.push(content.subarray(start));
  return lines;
}

const decoder = new TextDecoder("utf-8");

function codePoints(raw) {
  return Array.from(decoder.decode(raw), (ch) => ch.codePointAt(0));
}

function fromCodePoints(points, start, end) {
  let text = "";
  for (let i = start; i < end; i += 4096) {
    text += String.fromCodePoint(...points.slice(i, Math.min(end, i + 4096)));
  }
  return text;
}

function isDirectory(path) {
  try {
    return fs.statSync(path).isDirectory();
  } catch {
    return false;
  }
}

function trimTrailingSlashes(path) {
  let end = path.length;
  while (end > 0 && path[end - 1] === "/") end--;
  return path.slice(0, end);
}

function byCodeUnits(a, b) {
  return a < b ? -1 : a > b ? 1 : 0;
}

function describe(e) {
  if (e.code === "ENOENT") return "No such file or directory";
  if (e.code === "EACCES") return "Permission denied";
  if (e.code === "EISDIR") return "Is a directory";
  return e.message;
}

module.exports = { Grep };
