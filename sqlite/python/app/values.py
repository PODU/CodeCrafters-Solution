"""Comparing and printing column values (None, int, float, str or bytes)."""

import math
import re
from decimal import Decimal

from app.records import Value

# What the Java version's Long.parseLong and Double.parseDouble accept, so text
# turns into a number in exactly the same cases.
_INTEGER = re.compile(r"[+-]?[0-9]+")
_REAL = re.compile(r"[+-]?(NaN|Infinity|([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?[fFdD]?)")


def parse_integer(text: str) -> int | None:
    """A 64-bit integer, or None if the text isn't one."""
    if not _INTEGER.fullmatch(text):
        return None
    number = int(text)
    return number if -(1 << 63) <= number < 1 << 63 else None


def parse_real(text: str) -> float | None:
    if not _REAL.fullmatch(text):
        return None
    return float(text.rstrip("fFdD"))


def compare(a: Value, b: Value) -> int:
    """
    SQLite's sort order: NULL, then numbers, then text, then blobs. Text
    compares byte by byte as UTF-8, which is the default BINARY collation.
    """
    class_a = _sort_class(a)
    class_b = _sort_class(b)
    if class_a != class_b:
        return _sign(class_a - class_b)
    match a:
        case None:
            return 0
        case int() if isinstance(b, int):
            return _sign(a - b)
        case int() | float():
            return _compare_reals(float(a), float(b))
        case str():
            return _compare_bytes(a.encode("utf-8", "replace"), b.encode("utf-8", "replace"))
        case _:
            return _compare_bytes(a, b)


def _sort_class(value: Value) -> int:
    match value:
        case None:
            return 0
        case int() | float():
            return 1
        case str():
            return 2
        case _:
            return 3


def _sign(difference: int) -> int:
    return (difference > 0) - (difference < 0)


def _compare_reals(x: float, y: float) -> int:
    # NaN sorts after every other number and equals itself, as with Java's Double.compare.
    if math.isnan(x) or math.isnan(y):
        return math.isnan(x) - math.isnan(y)
    return (x > y) - (x < y)


def _compare_bytes(x: bytes, y: bytes) -> int:
    return (x > y) - (x < y)


def compare_loosely(a: Value, b: Value) -> int:
    """
    Comparison for WHERE. Like SQLite comparing a text column with a number,
    text that looks like a number is compared as one.
    """
    if isinstance(a, int | float) and isinstance(b, str):
        number = as_number(b)
        return compare(a, b if number is None else number)
    if isinstance(a, str) and isinstance(b, int | float):
        number = as_number(a)
        return compare(a if number is None else number, b)
    return compare(a, b)


def as_number(text: str) -> int | float | None:
    text = text.strip()
    number = parse_integer(text)
    return number if number is not None else parse_real(text)


def format(value: Value) -> str:
    """Formats a value the way the sqlite3 shell prints it: NULL as nothing at all."""
    match value:
        case None:
            return ""
        case float():
            return _format_real(value)
        case bytes():
            return value.decode("utf-8", "replace")
        case _:
            return str(value)


def _format_real(d: float) -> str:
    if math.isinf(d):
        return "Inf" if d > 0 else "-Inf"
    if math.isnan(d):
        raise ValueError("can't print NaN")
    # Whole numbers keep a ".0", as in SQLite.
    if d == math.floor(d) and abs(d) < 1e15:
        return f"{int(d)}.0"
    # Otherwise, print the fewest digits that still give back the same float.
    # The Java version writes those digits out with BigDecimal.toString, which
    # switches to scientific notation in its own way, so do the same here.
    sign, digits, exponent = Decimal(repr(d)).normalize().as_tuple()
    unscaled = "".join(map(str, digits))
    if 1e-3 <= abs(d) < 1e7:
        scale = -exponent
    else:
        # Java's Double.toString writes these as d.dddE<n>, keeping at least one digit after the point.
        if len(unscaled) == 1:
            unscaled += "0"
        scale = len(unscaled) - 1 - (len(digits) - 1 + exponent)
    adjusted = len(unscaled) - 1 - scale
    minus = "-" if sign else ""
    if scale >= 0 and adjusted >= -6:
        if scale == 0:
            return minus + unscaled
        padded = unscaled.rjust(scale + 1, "0")
        return f"{minus}{padded[:-scale]}.{padded[-scale:]}"
    mantissa = unscaled[0] + ("." + unscaled[1:] if len(unscaled) > 1 else "")
    return f"{minus}{mantissa}E{'+' if adjusted > 0 else ''}{adjusted}"
