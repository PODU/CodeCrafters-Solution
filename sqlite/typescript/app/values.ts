// Integers are bigint because SQLite's are 64-bit.
export type Value = null | bigint | number | string | Uint8Array;

const MIN_LONG = -(2n ** 63n);
const MAX_LONG = 2n ** 63n - 1n;

const utf8 = new TextEncoder();
const utf8Decoder = new TextDecoder("utf-8", { ignoreBOM: true });

// NULL < numbers < text < blobs. Text uses BINARY collation (UTF-8 bytes).
export function compare(a: Value, b: Value): number {
  const ca = sortClass(a);
  const cb = sortClass(b);
  if (ca !== cb) {
    return sign(ca - cb);
  }
  if (a === null) {
    return 0;
  }
  if (typeof a === "bigint" && typeof b === "bigint") {
    return a < b ? -1 : a > b ? 1 : 0;
  }
  if (typeof a === "bigint" || typeof a === "number") {
    // mixed int/real: compare as doubles
    return compareDoubles(Number(a), Number(b));
  }
  if (typeof a === "string") {
    return compareBytes(utf8.encode(a), utf8.encode(b as string));
  }
  return compareBytes(a, b as Uint8Array);
}

function sortClass(value: Value): number {
  if (value === null) {
    return 0;
  }
  switch (typeof value) {
    case "bigint":
    case "number":
      return 1;
    case "string":
      return 2;
    default:
      return 3;
  }
}

function sign(n: number): number {
  return n < 0 ? -1 : n > 0 ? 1 : 0;
}

function compareDoubles(a: number, b: number): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

function compareBytes(a: Uint8Array, b: Uint8Array): number {
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) {
    if (a[i] !== b[i]) {
      return a[i]! < b[i]! ? -1 : 1;
    }
  }
  return sign(a.length - b.length);
}

// For WHERE: numeric-looking text compares as a number against numbers.
export function compareLoosely(a: Value, b: Value): number {
  if (isNumber(a) && typeof b === "string") {
    return compare(a, asNumber(b) ?? b);
  }
  if (typeof a === "string" && isNumber(b)) {
    return compare(asNumber(a) ?? a, b);
  }
  return compare(a, b);
}

function isNumber(value: Value): value is bigint | number {
  return typeof value === "bigint" || typeof value === "number";
}

function asNumber(text: string): bigint | number | null {
  const trimmed = text.trim();
  return parseLong(trimmed) ?? parseDouble(trimmed);
}

// Like Long.parseLong, but null instead of throwing.
export function parseLong(text: string): bigint | null {
  if (!/^[+-]?\d+$/.test(text)) {
    return null;
  }
  const value = BigInt(text);
  return value < MIN_LONG || value > MAX_LONG ? null : value;
}

// Like Double.parseDouble (accepts NaN, Infinity, f/d suffixes), null on failure.
export function parseDouble(text: string): number | null {
  const trimmed = text.trim();
  const match = /^([+-]?)(?:(NaN)|(Infinity)|((?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)[fFdD]?)$/.exec(trimmed);
  if (match === null) {
    return null;
  }
  const negative = match[1] === "-";
  if (match[2] !== undefined) {
    return NaN;
  }
  const magnitude = match[3] !== undefined ? Infinity : Number(match[4]);
  return negative ? -magnitude : magnitude;
}

// As the sqlite3 shell prints it (NULL is empty).
export function format(value: Value): string {
  if (value === null) {
    return "";
  }
  if (typeof value === "number") {
    return formatReal(value);
  }
  if (value instanceof Uint8Array) {
    return utf8Decoder.decode(value);
  }
  return value.toString();
}

function formatReal(d: number): string {
  if (d === Infinity || d === -Infinity) {
    return d > 0 ? "Inf" : "-Inf";
  }
  if (Number.isNaN(d)) {
    return "NaN";
  }
  // Whole numbers keep ".0" like SQLite; otherwise shortest round-trip digits.
  if (Number.isInteger(d) && Math.abs(d) < 1e15) {
    return `${BigInt(d)}.0`;
  }
  return javaDecimal(d);
}

// Reproduces Java's BigDecimal.valueOf(d).toString() (e.g. "1.5E+20").
function javaDecimal(d: number): string {
  // toExponential() yields the shortest round-trip digits, like Double.toString.
  const [mantissa, exponentText] = Math.abs(d).toExponential().split("e") as [string, string];
  const exponent = Number(exponentText);
  let digits = mantissa.replace(".", "");
  // Outside [1e-3, 1e7) Double.toString gives e.g. "1.0E-5", and BigDecimal keeps that 0.
  const plain = Math.abs(d) >= 1e-3 && Math.abs(d) < 1e7;
  if (!plain && digits.length === 1) {
    digits += "0";
  }
  const scale = digits.length - 1 - exponent;
  const adjusted = digits.length - 1 - scale;

  let text: string;
  if (scale >= 0 && adjusted >= -6) {
    if (scale === 0) {
      text = digits;
    } else if (digits.length > scale) {
      text = `${digits.slice(0, digits.length - scale)}.${digits.slice(digits.length - scale)}`;
    } else {
      text = `0.${"0".repeat(scale - digits.length)}${digits}`;
    }
  } else {
    const fraction = digits.length > 1 ? `.${digits.slice(1)}` : "";
    text = `${digits[0]}${fraction}E${adjusted > 0 ? "+" : ""}${adjusted}`;
  }
  return d < 0 ? `-${text}` : text;
}
