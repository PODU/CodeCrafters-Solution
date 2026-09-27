// Reading parsed JSON leniently, the way the reference solution reads Jackson
// nodes: a missing field or a value of the wrong type is never a crash, just
// a default.

/** A JSON object, as opposed to an array, a primitive or null. */
export function isObject(node) {
  return node !== null && typeof node === "object" && !Array.isArray(node);
}

/** node.path(key): the field, or undefined when node isn't an object or doesn't have it. */
export function path(node, key) {
  return isObject(node) && Object.hasOwn(node, key) ? node[key] : undefined;
}

/**
 * node.asText() / node.asText(defaultValue). Strings, numbers and booleans read
 * as text, objects and arrays as "". A missing value is defaultValue (or "");
 * null is defaultValue (or "null").
 */
export function asText(node, defaultValue) {
  if (node === undefined) {
    return defaultValue ?? "";
  }
  if (node === null) {
    return defaultValue ?? "null";
  }
  if (typeof node === "string") {
    return node;
  }
  if (typeof node === "number" || typeof node === "boolean") {
    return String(node);
  }
  return "";
}

const INT_MIN = -2147483648;
const INT_MAX = 2147483647;

function toInt(value) {
  if (Number.isNaN(value)) {
    return 0;
  }
  return Math.min(INT_MAX, Math.max(INT_MIN, Math.trunc(value)));
}

/** node.asInt(defaultValue): numbers are truncated, numeric strings are parsed, booleans are 1 or 0. */
export function asInt(node, defaultValue) {
  if (typeof node === "number") {
    return toInt(node);
  }
  if (typeof node === "boolean") {
    return node ? 1 : 0;
  }
  if (typeof node === "string") {
    const trimmed = node.trim();
    if (/^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(trimmed)) {
      return toInt(Number(trimmed));
    }
  }
  return defaultValue;
}

/** A tool argument as text. A non-string value is passed on as its JSON. */
export function text(args, field) {
  const value = path(args, field);
  if (value === undefined || value === null) {
    throw new Error("missing required argument: " + field);
  }
  return typeof value === "string" ? value : JSON.stringify(value);
}
