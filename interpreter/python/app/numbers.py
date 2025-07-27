"""Lox has one number type, a double, printed three different ways depending on where it shows up.

These match the reference implementation the CodeCrafters tests compare against.
"""
import math


def literal(value: float) -> str:
    """For tokens and syntax trees: six decimals, trailing zeros trimmed, always a decimal point. 42 is 42.0."""
    fixed = "%.6f" % value
    trimmed = fixed.rstrip("0")
    return trimmed + "0" if trimmed.endswith(".") else trimmed


def _special(value: float):
    if math.isnan(value):
        return "NaN"
    if math.isinf(value):
        return "+Inf" if value > 0 else "-Inf"
    if value == 0:
        return "-0" if math.copysign(1, value) < 0 else "0"
    return None


def _shortest(value: float):
    """The shortest digits that read back as the same double, and the decimal exponent of the first digit."""
    mantissa, _, exponent = ("%r" % abs(value)).partition("e")
    whole, _, fraction = mantissa.partition(".")
    digits = (whole + fraction).lstrip("0")
    exp = int(exponent or 0) + len(whole) - 1
    if not whole.strip("0"):  # 0.00123: the leading zeros after the point shift the exponent
        exp = int(exponent or 0) - (len(fraction) - len(fraction.lstrip("0"))) - 1
    return digits.rstrip("0") or "0", exp


def plain(value: float) -> str:
    """For print: the shortest round-trip digits, never in exponent form. 42 is 42."""
    special = _special(value)
    if special:
        return special
    digits, exp = _shortest(value)
    sign = "-" if value < 0 else ""
    if exp < 0:
        return sign + "0." + "0" * (-exp - 1) + digits
    if len(digits) <= exp + 1:
        return sign + digits + "0" * (exp + 1 - len(digits))
    return sign + digits[:exp + 1] + "." + digits[exp + 1:]


def compact(value: float) -> str:
    """For the result of evaluate (Go's %v): exponent form from a million up and below 0.0001, as in 1e+06."""
    special = _special(value)
    if special:
        return special
    digits, exp = _shortest(value)
    if -4 <= exp < 6:
        return plain(value)
    mantissa = digits if len(digits) == 1 else digits[0] + "." + digits[1:]
    return "%s%se%s%02d" % ("-" if value < 0 else "", mantissa, "-" if exp < 0 else "+", abs(exp))
