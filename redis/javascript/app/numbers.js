"use strict";
// Printing doubles the way the reference (and Redis) does.

/** Splits a positive finite number's shortest round-trip repr into digits and a decimal exponent: value = 0.DIGITS * 10^point. */
function decimalDigits(value) {
  const text = String(value);
  const e = text.indexOf("e");
  let mantissa = e < 0 ? text : text.substring(0, e);
  const exponent = e < 0 ? 0 : Number(text.substring(e + 1));
  let dot = mantissa.indexOf(".");
  if (dot < 0) {
    dot = mantissa.length;
  }
  let digits = mantissa.replace(".", "");
  let point = dot + exponent;
  // Drop leading zeros (like 0.0012) so digits starts with a non-zero.
  const lead = digits.match(/^0*/)[0].length;
  digits = digits.substring(lead);
  point -= lead;
  digits = digits.replace(/0+$/, "");
  return { digits: digits || "0", point: digits ? point : 1 };
}

/** Plain notation from digits/point, with no exponent and no trailing zeros. */
function plain(digits, point) {
  if (point <= 0) {
    return "0." + "0".repeat(-point) + digits;
  }
  if (point >= digits.length) {
    return digits + "0".repeat(point - digits.length);
  }
  return digits.substring(0, point) + "." + digits.substring(point);
}

/**
 * No exponent, no trailing ".0", and just enough digits to read back the same
 * number. Geo scores like 3663832614298053 have to come out whole.
 */
function formatNumber(value) {
  if (value === Infinity) {
    return "inf";
  }
  if (value === -Infinity) {
    return "-inf";
  }
  if (Number.isInteger(value) && Math.abs(value) < 1e17) {
    return BigInt(value).toString();
  }
  if (Number.isNaN(value)) {
    return "NaN";
  }
  const { digits, point } = decimalDigits(Math.abs(value));
  return (value < 0 ? "-" : "") + plain(digits, point);
}

/** Java's String.format("%.Nf"): the shortest repr, rounded half-up to N decimals. */
function formatFixed(value, decimals) {
  if (Number.isNaN(value)) {
    return "NaN";
  }
  if (!Number.isFinite(value)) {
    return value > 0 ? "Infinity" : "-Infinity";
  }
  const negative = value < 0 || Object.is(value, -0);
  let { digits, point } = decimalDigits(Math.abs(value));
  if (digits === "0") {
    point = 1;
  }
  // Work with an integer string scaled by 10^decimals.
  const keep = point + decimals; // how many of the digits survive
  let whole;
  if (keep <= 0) {
    const roundUp = keep === 0 && digits[0] >= "5";
    whole = roundUp ? 1n : 0n;
  } else if (keep >= digits.length) {
    whole = BigInt(digits + "0".repeat(keep - digits.length));
  } else {
    whole = BigInt(digits.substring(0, keep));
    if (digits[keep] >= "5") {
      whole += 1n;
    }
  }
  let text = whole.toString();
  if (decimals > 0) {
    text = text.padStart(decimals + 1, "0");
    text = text.substring(0, text.length - decimals) + "." + text.substring(text.length - decimals);
  }
  return (negative ? "-" : "") + text;
}

module.exports = { formatNumber, formatFixed };
