import { NumberFormatError } from "./errors.ts";

const INTEGER = /^[+-]?[0-9]+$/;
const LONG_MIN = -(2n ** 63n);
const LONG_MAX = 2n ** 63n - 1n;
const INT_MIN = -(2n ** 31n);
const INT_MAX = 2n ** 31n - 1n;

/** A signed 64-bit integer, strictly: optional sign and digits, nothing else. */
export function parseBigLong(text: string): bigint {
  if (!INTEGER.test(text)) {
    throw new NumberFormatError(text);
  }
  const value = BigInt(text);
  if (value < LONG_MIN || value > LONG_MAX) {
    throw new NumberFormatError(text);
  }
  return value;
}

export function parseLong(text: string): number {
  return Number(parseBigLong(text));
}

export function parseInt32(text: string): number {
  const value = parseBigLong(text);
  if (value < INT_MIN || value > INT_MAX) {
    throw new NumberFormatError(text);
  }
  return Number(value);
}

export function fitsInLong(value: bigint): boolean {
  return value >= LONG_MIN && value <= LONG_MAX;
}

const DECIMAL = /^[+-]?(NaN|Infinity|(([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?)[fFdD]?)$/;

/** A floating point number, accepting what Java's Double.parseDouble accepts (minus hex floats). */
export function parseDouble(input: string): number {
  const trimmed = trimControl(input);
  if (!DECIMAL.test(trimmed)) {
    throw new NumberFormatError(input);
  }
  return Number(trimmed.replace(/[fFdD]$/, ""));
}

/** Strips leading and trailing chars up to and including space, like Java's String.trim(). */
export function trimControl(value: string): string {
  let start = 0;
  let end = value.length;
  while (start < end && value.charCodeAt(start) <= 0x20) {
    start++;
  }
  while (end > start && value.charCodeAt(end - 1) <= 0x20) {
    end--;
  }
  return value.slice(start, end);
}

/** The shortest digits that round-trip, as [sign, digits, position of the decimal point]. */
function decimalDigits(value: number): [string, string, number] {
  const [mantissa = "0", exponent = "0"] = value.toExponential().split("e");
  const sign = mantissa.startsWith("-") ? "-" : "";
  let digits = mantissa.replace("-", "").replace(".", "");
  digits = digits.replace(/0+$/, "") || "0";
  return [sign, digits, Number(exponent) + 1];
}

/** Plain notation (no exponent) for a set of digits and a decimal point position. */
function plain(digits: string, point: number): string {
  if (point <= 0) {
    return `0.${"0".repeat(-point)}${digits}`;
  }
  if (point >= digits.length) {
    return digits + "0".repeat(point - digits.length);
  }
  return `${digits.slice(0, point)}.${digits.slice(point)}`;
}

/**
 * Prints a double the way Redis does: no exponent, no trailing ".0", and just enough
 * digits to read back the same number. Geo scores like 3663832614298053 come out whole.
 */
export function formatNumber(value: number): string {
  if (!Number.isFinite(value)) {
    return value > 0 ? "inf" : "-inf";
  }
  if (Number.isInteger(value) && Math.abs(value) < 1e17) {
    return BigInt(value).toString();
  }
  const [sign, digits, point] = decimalDigits(value);
  return sign + plain(digits, point);
}

/** Like Java's String.format("%.Nf"): rounds half up on the shortest decimal digits. */
export function formatFixed(value: number, places: number): string {
  if (!Number.isFinite(value)) {
    return value > 0 ? "Infinity" : value < 0 ? "-Infinity" : "NaN";
  }
  const negative = value < 0 || Object.is(value, -0);
  const [, digits, point] = decimalDigits(Math.abs(value));
  // Every digit, integer part padded so there are at least `places` digits after the point.
  let whole = point > 0 ? digits.slice(0, point).padEnd(point, "0") : "0";
  let fraction = point > 0 ? digits.slice(point) : "0".repeat(-point) + digits;
  if (fraction.length > places) {
    const roundUp = fraction.charCodeAt(places) >= 0x35; // '5'
    fraction = fraction.slice(0, places);
    if (roundUp) {
      const all = (BigInt(whole + fraction) + 1n).toString().padStart(whole.length + places, "0");
      whole = all.slice(0, all.length - places) || "0";
      fraction = all.slice(all.length - places);
    }
  } else {
    fraction = fraction.padEnd(places, "0");
  }
  return (negative ? "-" : "") + whole + (places > 0 ? `.${fraction}` : "");
}
