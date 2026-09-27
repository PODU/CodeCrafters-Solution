import fs from "node:fs";

// Java's whitespace rules, so prompts, skill files and arguments are trimmed
// and split exactly as String.strip(), isBlank(), lines() and "\\s+" do.
// JavaScript's trim() and \s also treat no-break spaces and the BOM as
// whitespace, which Java does not.

/** Character.isWhitespace. */
export function isWhitespace(code) {
  if ((code >= 0x09 && code <= 0x0d) || (code >= 0x1c && code <= 0x1f)) {
    return true;
  }
  return (
    code === 0x20 ||
    code === 0x1680 ||
    (code >= 0x2000 && code <= 0x2006) ||
    (code >= 0x2008 && code <= 0x200a) ||
    code === 0x2028 ||
    code === 0x2029 ||
    code === 0x205f ||
    code === 0x3000
  );
}

/** String.stripLeading. */
export function stripLeading(text) {
  let start = 0;
  while (start < text.length && isWhitespace(text.charCodeAt(start))) {
    start++;
  }
  return text.substring(start);
}

/** String.strip. */
export function strip(text) {
  let end = text.length;
  while (end > 0 && isWhitespace(text.charCodeAt(end - 1))) {
    end--;
  }
  return stripLeading(text.substring(0, end));
}

/** String.isBlank. */
export function isBlank(text) {
  return strip(text).length === 0;
}

/** String.lines: splits on \n, \r and \r\n, with no empty line after a final line break. */
export function lines(text) {
  if (text.length === 0) {
    return [];
  }
  const parts = text.split(/\r\n|\r|\n/);
  if (parts[parts.length - 1] === "") {
    parts.pop();
  }
  return parts;
}

/** Java's \s and \S, which are ASCII only. */
export const JAVA_SPACE = "[ \\t\\n\\x0B\\f\\r]";
export const JAVA_NON_SPACE = "[^ \\t\\n\\x0B\\f\\r]";

/**
 * Files.readString(file, UTF_8): malformed UTF-8 is an error rather than
 * silently replaced, and a byte order mark is kept.
 */
export function readUtf8(file) {
  return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(fs.readFileSync(file));
}

/** String.equalsIgnoreCase, where other may be missing. */
export function equalsIgnoreCase(text, other) {
  return typeof other === "string" && text.toLowerCase() === other.toLowerCase();
}
