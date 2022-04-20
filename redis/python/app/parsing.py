"""Strict number parsing and formatting, matching the Java reference (Long.parseLong and friends)."""

import math
import re
from decimal import ROUND_HALF_UP, Context, Decimal

from .errors import NotAnInteger

_INTEGER = re.compile(r"[+-]?[0-9]+")
_DOUBLE = re.compile(
    r"[\x00-\x20]*[+-]?(?:NaN|Infinity|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)[fFdD]?[\x00-\x20]*"
)

_WIDE = Context(prec=1000)

LONG_MAX = (1 << 63) - 1
LONG_MIN = -(1 << 63)


def parse_long(text: str) -> int:
    """A signed 64-bit integer, or NotAnInteger."""
    if not _INTEGER.fullmatch(text):
        raise NotAnInteger(text)
    value = int(text)
    if value < LONG_MIN or value > LONG_MAX:
        raise NotAnInteger(text)
    return value


def parse_int(text: str) -> int:
    """A signed 32-bit integer, or NotAnInteger."""
    value = parse_long(text)
    if value < -(1 << 31) or value >= (1 << 31):
        raise NotAnInteger(text)
    return value


def parse_double(text: str) -> float:
    """Like Java's Double.parseDouble (minus hex floats). Raises ValueError."""
    if not _DOUBLE.fullmatch(text):
        raise ValueError(text)
    body = text.strip("".join(chr(c) for c in range(0x21))).rstrip("fFdD")
    return float(body)


def format_number(value: float) -> str:
    """No exponent, no trailing ".0", and just enough digits to read back the same number."""
    if math.isinf(value):
        return "inf" if value > 0 else "-inf"
    if value.is_integer() and abs(value) < 1e17:
        return str(int(value))
    return format(Decimal(repr(value)).normalize(), "f")


def format_fixed(value: float, places: int) -> str:
    """Java's String.format("%.Nf"): rounds the shortest decimal form half-up."""
    if math.isnan(value):
        return "NaN"
    if math.isinf(value):
        return "Infinity" if value > 0 else "-Infinity"
    exact = Decimal(repr(value))
    rounded = exact.quantize(Decimal(1).scaleb(-places), rounding=ROUND_HALF_UP, context=_WIDE)
    return format(rounded, "f")


def to_long(value: float) -> int:
    """Java's (long) cast of a double: truncates, NaN becomes 0, and it saturates."""
    if math.isnan(value):
        return 0
    if math.isinf(value):
        return LONG_MAX if value > 0 else LONG_MIN
    return max(LONG_MIN, min(LONG_MAX, int(value)))
