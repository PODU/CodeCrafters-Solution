import { jsonStrings, parseJson } from "./json.ts";
import type { HeaderList } from "./inspection.ts";
import type { Policy } from "./policy.ts";

const HOP_BY_HOP = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
]);

/** Drop hop-by-hop headers, headers nominated by Connection, and X-WAF-*. */
export function cleanHeaders(headers: HeaderList): HeaderList {
  const nominated = new Set<string>();
  for (const [name, value] of headers) {
    if (name.toLowerCase() !== "connection") continue;
    for (const token of value.split(",")) if (token.trim()) nominated.add(token.trim().toLowerCase());
  }
  return headers.filter(([name]) => {
    const lower = name.toLowerCase();
    return !HOP_BY_HOP.has(lower) && !nominated.has(lower) && !lower.startsWith("x-waf-");
  });
}

/** A deny pattern matches the body text or, for valid JSON, any decoded string or key. */
export function leaks(policy: Policy, body: Buffer): boolean {
  const text = body.toString("utf8");
  const candidates = [text];
  try {
    candidates.push(...jsonStrings(parseJson(text), true));
  } catch {
    // not valid JSON: raw-text scan only
  }
  return policy.response!.denyPatterns.some((pattern) => candidates.some((c) => pattern.test(c)));
}
