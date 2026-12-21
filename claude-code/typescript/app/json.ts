// Lenient lookups: the model's replies aren't always shaped the way we'd like.
export type Json = null | boolean | number | string | Json[] | JsonObject;
export type JsonObject = { [key: string]: Json };

export function isObject(value: Json | undefined): value is JsonObject {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function field(value: Json | undefined, name: string): Json | undefined {
  return isObject(value) && Object.hasOwn(value, name) ? value[name] : undefined;
}

// Missing -> fallback or "", null -> fallback or "null", objects/arrays -> "".
export function asText(value: Json | undefined, fallback?: string): string {
  if (value === undefined) return fallback ?? "";
  if (value === null) return fallback ?? "null";
  if (typeof value === "string") return value;
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  return "";
}

// Accepts numbers and numeric strings, truncated.
export function asInt(value: Json | undefined, fallback: number): number {
  if (typeof value === "number") return Math.trunc(value);
  if (typeof value === "boolean") return value ? 1 : 0;
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (/^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(trimmed)) return Math.trunc(Number(trimmed));
  }
  return fallback;
}

export function messageOf(error: unknown): string {
  if (error instanceof Error) return error.message || error.toString();
  return String(error);
}
