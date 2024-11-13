/**
 * Lox has a single number type, a double, but prints it three different ways
 * depending on where it shows up.
 */

/** Splits a finite non-negative double into BigInt mantissa and binary exponent: value = mantissa * 2^exponent. */
function decompose(value) {
  const view = new DataView(new ArrayBuffer(8));
  view.setFloat64(0, value);
  const bits = view.getBigUint64(0);
  const biased = Number((bits >> 52n) & 0x7ffn);
  const fraction = bits & 0xfffffffffffffn;
  if (biased === 0) return { mantissa: fraction, exponent: -1074 };
  return { mantissa: fraction | (1n << 52n), exponent: biased - 1075 };
}

/**
 * For tokens and syntax trees: like printf("%.6f") (correctly rounded, ties to even, from the
 * exact binary value), trailing zeros trimmed, always a decimal point. 42 is 42.0.
 * Done with BigInt because toFixed rounds ties away from zero and switches to exponent form at 1e21.
 */
export function literal(value) {
  const negative = value < 0 || Object.is(value, -0);
  const { mantissa, exponent } = decompose(Math.abs(value));
  let scaled; // round(|value| * 10^6), ties to even
  if (exponent >= 0) {
    scaled = (mantissa << BigInt(exponent)) * 1000000n;
  } else {
    const numerator = mantissa * 1000000n;
    const denominator = 1n << BigInt(-exponent);
    scaled = numerator / denominator;
    const twice = (numerator % denominator) * 2n;
    if (twice > denominator || (twice === denominator && (scaled & 1n) === 1n)) scaled += 1n;
  }
  const digits = scaled.toString().padStart(7, "0");
  const integer = digits.slice(0, -6);
  const fraction = digits.slice(-6).replace(/0+$/, "");
  return (negative ? "-" : "") + integer + "." + (fraction === "" ? "0" : fraction);
}

/**
 * The shortest round-trip digits of a finite, non-zero double (from String(n)), as
 * { negative, digits, point } where |value| = 0.digits * 10^point, digits without leading/trailing zeros.
 */
function shortest(value) {
  const [mantissa, power] = String(Math.abs(value)).split("e");
  const [integer, fraction = ""] = mantissa.split(".");
  let digits = integer + fraction;
  let point = integer.length + (power === undefined ? 0 : Number(power));
  while (digits.startsWith("0")) {
    digits = digits.slice(1);
    point--;
  }
  digits = digits.replace(/0+$/, "");
  return { negative: value < 0, digits, point };
}

function special(value) {
  if (Number.isNaN(value)) return "NaN";
  if (value === Infinity) return "+Inf";
  if (value === -Infinity) return "-Inf";
  return Object.is(value, -0) ? "-0" : "0";
}

/** For print: the shortest digits that read back as the same double, never in exponent form. 42 is 42. */
export function plain(value) {
  if (!Number.isFinite(value) || value === 0) return special(value);
  const { negative, digits, point } = shortest(value);
  let body;
  if (point <= 0) {
    body = "0." + "0".repeat(-point) + digits;
  } else if (point >= digits.length) {
    body = digits + "0".repeat(point - digits.length);
  } else {
    body = digits.slice(0, point) + "." + digits.slice(point);
  }
  return (negative ? "-" : "") + body;
}

/** For the evaluate command's result (Go's %v): exponent form from 1e+06 up and below 0.0001. */
export function compact(value) {
  if (!Number.isFinite(value) || value === 0) return special(value);
  const { negative, digits, point } = shortest(value);
  const exponent = point - 1;
  if (exponent >= -4 && exponent < 6) return plain(value);
  const mantissa = digits.length === 1 ? digits : digits[0] + "." + digits.slice(1);
  const sign = exponent < 0 ? "-" : "+";
  return (negative ? "-" : "") + mantissa + "e" + sign + String(Math.abs(exponent)).padStart(2, "0");
}

/** What tokenize prints in the literal column: strings bare, numbers as literal(), null otherwise. */
export function describeLiteral(value) {
  if (typeof value === "number") return literal(value);
  return value === null ? "null" : String(value);
}
