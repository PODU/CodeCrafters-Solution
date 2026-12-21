import { isBlank, isWhitespace, lines as splitLines, strip, stripLeading } from "./text.ts";

/**
 * SKILL.md frontmatter + body. The YAML is read as a flat string map, which is
 * all skill metadata needs. Handles:
 *   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
 *   key: |                   key: >                       plain values that wrap
 *     literal lines            folded lines                 onto indented lines
 * Nested maps and lists are kept as their raw text.
 */
export interface Frontmatter {
  fields: Map<string, string>;
  body: string;
}

export function parseFrontmatter(text: string): Frontmatter {
  let normalized = text.replaceAll("\r\n", "\n");
  if (normalized.startsWith("\uFEFF")) {
    normalized = normalized.substring(1);
  }
  const lines = splitLines(normalized);
  if (lines.length === 0 || strip(lines[0]!) !== "---") {
    return { fields: new Map(), body: strip(normalized) };
  }
  let end = -1;
  for (let i = 1; i < lines.length; i++) {
    if (strip(lines[i]!) === "---") {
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

function parseYaml(lines: string[]): Map<string, string> {
  const fields = new Map<string, string>();
  let i = 0;
  while (i < lines.length) {
    const line = lines[i]!;
    if (isBlank(line) || stripLeading(line).startsWith("#") || isWhitespace(line[0])) {
      i++; // blank, comment, or orphaned indentation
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

    const start = i;
    while (i < lines.length && (isBlank(lines[i]!) || isWhitespace(lines[i]![0]))) {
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

// Wrapped plain/quoted values: line breaks fold to single spaces.
function joinFolded(first: string, continuation: string[]): string {
  let value = first;
  for (const line of continuation) {
    if (!isBlank(line)) {
      value += (value.length === 0 ? "" : " ") + strip(line);
    }
  }
  return value;
}

// "|" keeps line breaks, ">" folds them. Common indentation is removed.
function blockScalar(literal: boolean, lines: string[]): string {
  let indent = Number.MAX_SAFE_INTEGER;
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

function doubleQuoted(raw: string): string {
  let value = "";
  for (let i = 1; i < raw.length; i++) {
    const c = raw[i]!;
    if (c === '"') {
      break;
    }
    if (c === "\\" && i + 1 < raw.length) {
      const escaped = raw[++i]!;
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
          value += escaped; // \" \\ \/ etc.
      }
    } else {
      value += c;
    }
  }
  return value;
}

function singleQuoted(raw: string): string {
  let value = "";
  for (let i = 1; i < raw.length; i++) {
    const c = raw[i]!;
    if (c === "'") {
      if (i + 1 < raw.length && raw[i + 1] === "'") {
        value += "'";
        i++;
        continue;
      }
      break;
    }
    value += c;
  }
  return value;
}

// " #" starts a comment in a plain value.
function stripComment(value: string): string {
  const hash = value.indexOf(" #");
  return strip(hash >= 0 ? value.substring(0, hash) : value);
}
