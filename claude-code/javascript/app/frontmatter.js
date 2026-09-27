import { isBlank, isWhitespace, lines as splitLines, strip, stripLeading } from "./strings.js";

/**
 * Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
 * flat map of strings, which is all skill metadata needs. It understands:
 *   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
 *   key: |                   key: >                       plain values that wrap
 *     literal lines            folded lines                 onto indented lines
 * Nested maps and lists are kept as their raw text.
 *
 * Returns { fields: Map<string, string>, body: string }.
 */
export function parseFrontmatter(text) {
  let normalized = text.replaceAll("\r\n", "\n");
  if (normalized.startsWith("﻿")) {
    normalized = normalized.substring(1);
  }
  const lines = splitLines(normalized);
  if (lines.length === 0 || strip(lines[0]) !== "---") {
    return { fields: new Map(), body: strip(normalized) }; // no frontmatter: it's all body
  }
  let end = -1;
  for (let i = 1; i < lines.length; i++) {
    if (strip(lines[i]) === "---") {
      end = i;
      break;
    }
  }
  if (end < 0) {
    return { fields: new Map(), body: strip(normalized) };
  }
  const body = strip(lines.slice(end + 1).join("\n"));
  return { fields: parseYaml(lines.slice(1, end)), body };
}

function startsWithWhitespace(line) {
  return line.length > 0 && isWhitespace(line.charCodeAt(0));
}

function parseYaml(lines) {
  const fields = new Map();
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (isBlank(line) || stripLeading(line).startsWith("#") || startsWithWhitespace(line)) {
      i++; // blank, a comment, or stray indentation that belongs to nothing
      continue;
    }
    const colon = line.indexOf(":");
    if (colon <= 0) {
      i++;
      continue;
    }
    const key = strip(line.substring(0, colon));
    const value = strip(line.substring(colon + 1));
    i++;

    // Gather the indented lines that continue this key.
    const start = i;
    while (i < lines.length && (isBlank(lines[i]) || startsWithWhitespace(lines[i]))) {
      i++;
    }
    const continuation = lines.slice(start, i);

    if (value.startsWith("|") || value.startsWith(">")) {
      fields.set(key, blockScalar(value.startsWith("|"), continuation));
    } else if (value.startsWith('"')) {
      fields.set(key, doubleQuoted(joinFolded(value, continuation)));
    } else if (value.startsWith("'")) {
      fields.set(key, singleQuoted(joinFolded(value, continuation)));
    } else {
      fields.set(key, stripComment(joinFolded(value, continuation)));
    }
  }
  return fields;
}

/** Plain and quoted values can wrap; the line breaks fold into single spaces. */
function joinFolded(first, continuation) {
  let value = first;
  for (const line of continuation) {
    if (!isBlank(line)) {
      value += (value.length === 0 ? "" : " ") + strip(line);
    }
  }
  return value;
}

/** "|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed. */
function blockScalar(literal, lines) {
  let indent = Infinity;
  for (const line of lines) {
    if (!isBlank(line)) {
      indent = Math.min(indent, line.length - stripLeading(line).length);
    }
  }
  let value = "";
  for (const line of lines) {
    const content = isBlank(line) ? "" : line.substring(indent);
    if (value.length > 0) {
      value += literal || content.length === 0 ? "\n" : " ";
    }
    value += content;
  }
  return strip(value);
}

function doubleQuoted(raw) {
  let value = "";
  for (let i = 1; i < raw.length; i++) {
    const c = raw[i];
    if (c === '"') {
      break;
    }
    if (c === "\\" && i + 1 < raw.length) {
      const escaped = raw[++i];
      switch (escaped) {
        case "n":
          value += "\n";
          break;
        case "t":
          value += "\t";
          break;
        case "0":
          value += "\0";
          break;
        default:
          value += escaped; // \" \\ \/ and anything else stand for themselves
      }
    } else {
      value += c;
    }
  }
  return value;
}

function singleQuoted(raw) {
  let value = "";
  for (let i = 1; i < raw.length; i++) {
    const c = raw[i];
    if (c === "'") {
      if (i + 1 < raw.length && raw[i + 1] === "'") {
        value += "'"; // '' is an escaped quote
        i++;
        continue;
      }
      break;
    }
    value += c;
  }
  return value;
}

/** In a plain value, " #" starts a comment. */
function stripComment(value) {
  const hash = value.indexOf(" #");
  return strip(hash >= 0 ? value.substring(0, hash) : value);
}
