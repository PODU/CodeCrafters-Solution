/**
 * Lox has a single number type, a double, but prints it three different ways
 * depending on where it shows up. These match the reference implementation
 * the tests compare against.
 */

/** For tokens and syntax trees: like printf("%.6f") on the exact binary value, trailing zeros trimmed. 42 is 42.0. */
export function literal(value: number): string {
  if (!Number.isFinite(value)) {
    return plain(value);
  }
  // Split the double into mantissa * 2^exponent and round mantissa * 2^exponent * 10^6 exactly, ties to even.
  // (toFixed rounds ties away from zero and switches to exponent form from 1e21 up.)
  const view = new DataView(new ArrayBuffer(8));
  view.setFloat64(0, value);
  const bits = view.getBigUint64(0);
  const negative = bits >> 63n === 1n;
  const biased = Number((bits >> 52n) & 0x7ffn);
  const fraction = bits & 0xfffffffffffffn;
  const mantissa = biased === 0 ? fraction : fraction | (1n << 52n);
  const exponent = (biased === 0 ? 1 : biased) - 1075;

  let scaled: bigint;
  if (exponent >= 0) {
    scaled = (mantissa << BigInt(exponent)) * 1000000n;
  } else {
    const numerator = mantissa * 1000000n;
    const denominator = 1n << BigInt(-exponent);
    scaled = numerator / denominator;
    const twice = (numerator % denominator) * 2n;
    if (twice > denominator || (twice === denominator && scaled % 2n === 1n)) {
      scaled += 1n;
    }
  }

  const digits = scaled.toString().padStart(7, "0");
  const whole = digits.slice(0, -6);
  const decimals = digits.slice(-6).replace(/0+$/, "");
  return (negative ? "-" : "") + whole + "." + (decimals === "" ? "0" : decimals);
}

/** The shortest digits that read back as the same double, and the power of ten of the first digit. */
function shortest(value: number): { digits: string; exponent: number } {
  const [mantissa, power] = Math.abs(value).toExponential().split("e");
  return { digits: mantissa.replace(".", ""), exponent: Number(power) };
}

/** For print: the shortest digits that read back as the same double, never in exponent form. 42 is 42. */
export function plain(value: number): string {
  if (Number.isNaN(value)) {
    return "NaN";
  }
  if (!Number.isFinite(value)) {
    return value > 0 ? "+Inf" : "-Inf";
  }
  if (value === 0) {
    return Object.is(value, -0) ? "-0" : "0";
  }
  const { digits, exponent } = shortest(value);
  let text: string;
  if (exponent < 0) {
    text = "0." + "0".repeat(-exponent - 1) + digits;
  } else if (exponent >= digits.length - 1) {
    text = digits + "0".repeat(exponent - digits.length + 1);
  } else {
    text = digits.slice(0, exponent + 1) + "." + digits.slice(exponent + 1);
  }
  return (value < 0 ? "-" : "") + text;
}

/**
 * For the result of the evaluate command, which the reference prints with
 * Go's default float format: the same shortest digits, but in exponent form
 * from a million up and below 0.0001, as in 1e+06 or 1e-05.
 */
export function compact(value: number): string {
  if (!Number.isFinite(value) || value === 0) {
    return plain(value);
  }
  const { digits, exponent } = shortest(value);
  if (exponent >= -4 && exponent < 6) {
    return plain(value);
  }
  const mantissa = digits.length === 1 ? digits : digits[0] + "." + digits.slice(1);
  const sign = exponent < 0 ? "-" : "+";
  const power = String(Math.abs(exponent)).padStart(2, "0");
  return (value < 0 ? "-" : "") + mantissa + "e" + sign + power;
}

/** What tokenize prints in the literal column: strings bare, numbers as literal(), and null when there's nothing. */
export function describeLiteral(value: number | string | null): string {
  if (typeof value === "number") {
    return literal(value);
  }
  return value === null ? "null" : value;
}
