/**
 * Comparing and printing column values: null, BigInt (integers), Number
 * (reals), string or Buffer (blobs). Plus a few helpers that parse and compare
 * text the way the Java version's library calls do.
 */

const MIN_LONG = -(2n ** 63n);
const MAX_LONG = 2n ** 63n - 1n;

/**
 * SQLite's sort order: NULL, then numbers, then text, then blobs. Text
 * compares byte by byte as UTF-8, which is the default BINARY collation.
 */
export function compare(a, b) {
  const classA = sortClass(a);
  const classB = sortClass(b);
  if (classA !== classB) {
    return Math.sign(classA - classB);
  }
  switch (classA) {
    case 0:
      return 0;
    case 1:
      // Two integers compare exactly. Otherwise both become doubles, as in the Java version.
      return typeof a === "bigint" && typeof b === "bigint" ? order(a, b) : order(Number(a), Number(b));
    case 2:
      // JavaScript compares strings by UTF-16 code unit, which isn't quite UTF-8 byte order.
      return Buffer.compare(Buffer.from(a, "utf8"), Buffer.from(b, "utf8"));
    default:
      return Buffer.compare(a, b);
  }
}

function order(a, b) {
  return a < b ? -1 : a > b ? 1 : 0;
}

function sortClass(value) {
  if (value === null) {
    return 0;
  }
  if (isNumber(value)) {
    return 1;
  }
  return typeof value === "string" ? 2 : 3;
}

function isNumber(value) {
  return typeof value === "bigint" || typeof value === "number";
}

/**
 * Comparison for WHERE. Like SQLite comparing a text column with a number,
 * text that looks like a number is compared as one.
 */
export function compareLoosely(a, b) {
  if (isNumber(a) && typeof b === "string") {
    return compare(a, asNumber(b) ?? b);
  }
  if (typeof a === "string" && isNumber(b)) {
    return compare(asNumber(a) ?? a, b);
  }
  return compare(a, b);
}

function asNumber(text) {
  const stripped = strip(text);
  return parseLong(stripped) ?? parseDouble(stripped);
}

/** Like Java's Long.parseLong: a BigInt, or null if text isn't a whole number that fits in 64 bits. */
export function parseLong(text) {
  if (!/^[+-]?[0-9]+$/.test(text)) {
    return null;
  }
  const value = BigInt(text);
  return value >= MIN_LONG && value <= MAX_LONG ? value : null;
}

/**
 * Like Java's Double.parseDouble: a Number, or null if text isn't one.
 * Number() is too forgiving here: it reads "" as 0 and "0x10" as 16.
 * (Java's hexadecimal floats, like "0x1p3", aren't handled.)
 */
export function parseDouble(text) {
  const trimmed = text.replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, "");
  const match = /^([+-]?)(?:(NaN)|(Infinity)|((?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)[fFdD]?)$/.exec(trimmed);
  if (!match) {
    return null;
  }
  if (match[2]) {
    return NaN;
  }
  const magnitude = match[3] ? Infinity : Number(match[4]);
  return match[1] === "-" ? -magnitude : magnitude;
}

/** Trims what Java's String.strip() does. String.prototype.trim() would also eat no-break spaces. */
export function strip(text) {
  return text.replace(JAVA_WHITESPACE, "");
}

const SPACE = "\\t-\\r\\x1c-\\x20\\u1680\\u2000-\\u2006\\u2008-\\u200a\\u2028\\u2029\\u205f\\u3000";
const JAVA_WHITESPACE = new RegExp(`^[${SPACE}]+|[${SPACE}]+$`, "g");
const ONE_SPACE = new RegExp(`^[${SPACE}]$`);

/** True for the same characters as Java's Character.isWhitespace(). */
export function isWhitespace(c) {
  return ONE_SPACE.test(c);
}

/** Like Java's equalsIgnoreCase: the same length, and each character matches ignoring case. */
export function equalsIgnoreCase(a, b) {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i] && a[i].toUpperCase() !== b[i].toUpperCase() && a[i].toLowerCase() !== b[i].toLowerCase()) {
      return false;
    }
  }
  return true;
}

/** Formats a value the way the sqlite3 shell prints it: NULL as nothing at all. */
export function format(value) {
  if (value === null) {
    return "";
  }
  if (typeof value === "number") {
    return formatReal(value);
  }
  if (Buffer.isBuffer(value)) {
    return value.toString("utf8");
  }
  return String(value);
}

function formatReal(d) {
  if (d === Infinity || d === -Infinity) {
    return d > 0 ? "Inf" : "-Inf";
  }
  // Whole numbers keep a ".0", as in SQLite.
  if (Number.isInteger(d) && Math.abs(d) < 1e15) {
    return `${Math.trunc(d)}.0`;
  }
  if (Number.isNaN(d)) {
    return "NaN";
  }
  return formatShortest(d);
}

/**
 * Otherwise, print the fewest digits that still give back the same double.
 * The Java version gets this from BigDecimal.valueOf(d).toString(), and this
 * copies its layout: plain digits down to 1e-6, like "0.000015", and
 * scientific notation past that or for big whole numbers, like "1.0E+20".
 */
function formatShortest(d) {
  // toExponential() with no argument gives the shortest digits, like "1.5e-7".
  const [mantissa, exponentText] = Math.abs(d).toExponential().split("e");
  const exponent = Number(exponentText);
  let digits = mantissa.replace(".", "");
  if (digits.length === 1) {
    digits += "0"; // Double.toString always has a digit after the point, as in "1.0E20"
  }
  // In Java's terms, the value is digits * 10^-scale.
  const scale = digits.length - 1 - exponent;
  const sign = d < 0 ? "-" : "";

  // From 1e-3 up to 1e7, Double.toString writes plain digits, and so does JavaScript.
  if (exponent >= -3 && exponent < 7) {
    return sign + Math.abs(d).toString();
  }
  if (scale === 0) {
    return sign + digits;
  }
  if (scale > 0 && exponent >= -6) {
    if (digits.length > scale) {
      return `${sign}${digits.slice(0, digits.length - scale)}.${digits.slice(digits.length - scale)}`;
    }
    return `${sign}0.${"0".repeat(scale - digits.length)}${digits}`;
  }
  const rest = digits.length > 1 ? `.${digits.slice(1)}` : "";
  return `${sign}${digits[0]}${rest}E${exponent > 0 ? "+" : ""}${exponent}`;
}
