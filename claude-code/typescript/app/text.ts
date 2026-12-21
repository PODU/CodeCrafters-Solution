import { readFile } from "node:fs/promises";

/**
 * These follow Java's rules rather than JS's: Character.isWhitespace excludes
 * NBSP but includes \x1C-\x1F, regex \s is ASCII-only, and String.lines()
 * splits on \n, \r and \r\n. Skill parsing depends on the exact behavior.
 */

// Character.isWhitespace
const WHITESPACE = /^[\t-\r\x1C-\x20\u1680\u2000-\u2006\u2008-\u200A\u2028\u2029\u205F\u3000]$/;

// Java's \s and \S
export const REGEX_SPACE = "[ \\t\\n\\x0B\\f\\r]";
export const REGEX_NON_SPACE = "[^ \\t\\n\\x0B\\f\\r]";

// Like Files.readString: keeps the BOM, throws on invalid UTF-8.
export async function readUtf8(path: string): Promise<string> {
  return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(await readFile(path));
}

export function isWhitespace(char: string | undefined): boolean {
  return char !== undefined && WHITESPACE.test(char);
}

export function strip(text: string): string {
  return stripTrailing(stripLeading(text));
}

export function stripLeading(text: string): string {
  let start = 0;
  while (start < text.length && isWhitespace(text[start])) start++;
  return text.slice(start);
}

export function stripTrailing(text: string): string {
  let end = text.length;
  while (end > 0 && isWhitespace(text[end - 1])) end--;
  return text.slice(0, end);
}

export function isBlank(text: string): boolean {
  return stripLeading(text).length === 0;
}

// String.lines(): no trailing empty line, and [] for "".
export function lines(text: string): string[] {
  if (text.length === 0) return [];
  const out = text.split(/\r\n|\r|\n/);
  if (out[out.length - 1] === "") out.pop();
  return out;
}
