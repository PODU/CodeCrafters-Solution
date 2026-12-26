import { casefold } from "./casefold.ts";
import { JsonError, jsonStrings, parseStrictJson } from "./json.ts";
import type { Policy } from "./policy.ts";

/** A firewall rejection raised before detection or forwarding. */
export class RequestError extends Error {
  status: number;
  rule: string;
  constructor(status: number, rule: string) {
    super(rule);
    this.status = status;
    this.rule = rule;
  }
}

export const invalid = () => new RequestError(400, "invalid_request");
export const tooLarge = () => new RequestError(413, "body_too_large");
export const unsupported = () => new RequestError(415, "unsupported_body");

const strictUtf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function decodeUtf8Strict(bytes: Uint8Array): string {
  try {
    return strictUtf8.decode(bytes);
  } catch {
    throw invalid();
  }
}

/** Lossy UTF-8: invalid sequences become U+FFFD (inspection only). */
export const decodeUtf8Lossy = (bytes: Buffer): string => bytes.toString("utf8");

function hexValue(c: number): number {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  return -1;
}

/**
 * Decode exactly one layer of %XX escapes into strict UTF-8. With plus set,
 * '+' becomes a space (query and form semantics).
 */
export function percentDecode(raw: Buffer, plus: boolean): string {
  const out = Buffer.alloc(raw.length);
  let length = 0;
  for (let i = 0; i < raw.length; i++) {
    const c = raw[i];
    if (c === 0x25) {
      const high = i + 2 < raw.length ? hexValue(raw[i + 1]) : -1;
      const low = i + 2 < raw.length ? hexValue(raw[i + 2]) : -1;
      if (high < 0 || low < 0) throw invalid();
      out[length++] = (high << 4) | low;
      i += 2;
    } else if (c === 0x2b && plus) {
      out[length++] = 0x20;
    } else {
      out[length++] = c;
    }
  }
  return decodeUtf8Strict(out.subarray(0, length));
}

function splitBytes(raw: Buffer, separator: number): Buffer[] {
  const parts: Buffer[] = [];
  let start = 0;
  for (let i = 0; i <= raw.length; i++) {
    if (i === raw.length || raw[i] === separator) {
      parts.push(raw.subarray(start, i));
      start = i + 1;
    }
  }
  return parts;
}

/**
 * One input per &-separated parameter (values only; names validated). A bare
 * parameter contributes itself for queries and "" for form bodies.
 */
export function decodePairs(raw: Buffer, bareIsValue: boolean): string[] {
  const values: string[] = [];
  for (const part of splitBytes(raw, 0x26)) {
    if (part.length === 0) continue;
    const eq = part.indexOf(0x3d);
    const name = eq < 0 ? part : part.subarray(0, eq);
    percentDecode(name, true);
    if (eq < 0) {
      values.push(bareIsValue ? percentDecode(part, true) : "");
    } else {
      values.push(percentDecode(part.subarray(eq + 1), true));
    }
  }
  return values;
}

/** Unicode NFKC normalization, then full case folding. */
export const canonical = (text: string): string => casefold(text.normalize("NFKC"));

/** The raw request target as received, plus its once-decoded path. */
export class Target {
  raw: Buffer;
  rawPath: Buffer;
  rawQuery: Buffer;
  hasQuery: boolean;
  path: string;

  constructor(raw: Buffer) {
    this.raw = raw;
    const q = raw.indexOf(0x3f);
    this.hasQuery = q >= 0;
    this.rawPath = q < 0 ? raw : raw.subarray(0, q);
    this.rawQuery = q < 0 ? Buffer.alloc(0) : raw.subarray(q + 1);
    this.path = percentDecode(this.rawPath, false);
  }
}

/** Request headers as received: [name, value] pairs with latin-1 values. */
export type HeaderList = [string, string][];

export function headerValue(headers: HeaderList, name: string): string | undefined {
  const lower = name.toLowerCase();
  return headers.find(([key]) => key.toLowerCase() === lower)?.[1];
}

function headerValues(headers: HeaderList, name: string): string[] {
  const lower = name.toLowerCase();
  return headers
    .filter(([key]) => key.toLowerCase() === lower)
    .map(([, value]) => decodeUtf8Lossy(Buffer.from(value, "latin1")));
}

const SUPPORTED = new Set(["application/json", "application/x-www-form-urlencoded", "text/plain"]);

export function bodyInputs(headers: HeaderList, body: Buffer, policy: Policy): string[] {
  if (!policy.inspection) return [decodeUtf8Lossy(body)];
  if (body.length === 0) return [];
  const encoding = (headerValue(headers, "Content-Encoding") ?? "").trim().toLowerCase();
  if (encoding !== "" && encoding !== "identity") throw unsupported();
  const mediaType = (headerValue(headers, "Content-Type") ?? "").split(";")[0].trim().toLowerCase();
  if (!SUPPORTED.has(mediaType)) throw unsupported();
  const text = decodeUtf8Strict(body);
  if (mediaType === "application/json") {
    try {
      return jsonStrings(parseStrictJson(text), false);
    } catch (error) {
      if (error instanceof JsonError) throw invalid();
      throw error;
    }
  }
  if (mediaType === "application/x-www-form-urlencoded") return decodePairs(body, false);
  return [text];
}

/** The separate inputs every detector inspects. */
export function inspectionInputs(target: Target, headers: HeaderList, body: Buffer, policy: Policy): string[] {
  let inputs: string[];
  if (!policy.normalization) {
    inputs = [decodeUtf8Lossy(target.raw)];
  } else {
    inputs = [target.path];
    if (target.hasQuery) inputs.push(...decodePairs(target.rawQuery, true));
    for (const name of policy.inspectHeaders) inputs.push(...headerValues(headers, name));
  }
  inputs.push(...bodyInputs(headers, body, policy));
  return policy.normalization ? inputs.map(canonical) : inputs;
}
