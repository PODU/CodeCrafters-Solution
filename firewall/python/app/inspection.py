"""Request validation and inspection-input extraction."""

import json
import re
import unicodedata
from urllib.parse import unquote_to_bytes


class RequestError(Exception):
    """A firewall rejection raised before detection or forwarding."""

    def __init__(self, status, rule):
        super().__init__(rule)
        self.status = status
        self.rule = rule


def invalid():
    return RequestError(400, "invalid_request")


def too_large():
    return RequestError(413, "body_too_large")


def unsupported():
    return RequestError(415, "unsupported_body")


_BAD_ESCAPE = re.compile(rb"%(?![0-9A-Fa-f]{2})")


def percent_decode(raw: bytes, plus: bool) -> str:
    """Decode exactly one layer of %XX escapes into strict UTF-8.

    unquote alone leaves %ZZ unchanged, so malformed escapes are checked first.
    """
    if _BAD_ESCAPE.search(raw):
        raise invalid()
    if plus:
        raw = raw.replace(b"+", b" ")
    try:
        return unquote_to_bytes(raw).decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise invalid() from None


def decode_pairs(raw: bytes, bare_is_value: bool) -> list:
    """One input per &-separated parameter (values only; names validated).

    A bare parameter contributes itself for queries and "" for form bodies.
    """
    values = []
    for part in raw.split(b"&"):
        if not part:
            continue
        name, sep, value = part.partition(b"=")
        percent_decode(name, True)
        if not sep:
            value = name if bare_is_value else b""
        values.append(percent_decode(value, True))
    return values


def canonical(text: str) -> str:
    return unicodedata.normalize("NFKC", text).casefold()


class Target:
    """The raw request target as received, plus its once-decoded path."""

    def __init__(self, raw: bytes):
        self.raw = raw
        self.raw_path, sep, self.raw_query = raw.partition(b"?")
        self.has_query = bool(sep)
        self.path = percent_decode(self.raw_path, False)


class Pairs(list):
    """A decoded JSON object as an ordered list of (key, value) pairs."""


def _reject_constant(name):
    raise ValueError(f"non-standard JSON constant {name}")


def _strict_pairs(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate JSON key")
    return Pairs(pairs)


def parse_strict_json(text: str):
    """One JSON value; no duplicate keys at any depth, no NaN/Infinity."""
    return json.loads(text, object_pairs_hook=_strict_pairs, parse_constant=_reject_constant)


def parse_json(text: str):
    """One JSON value keeping every member, duplicates included."""
    return json.loads(text, object_pairs_hook=Pairs, parse_constant=_reject_constant)


def json_strings(value, with_keys: bool) -> list:
    out = []
    stack = [value]
    while stack:
        node = stack.pop()
        if isinstance(node, str):
            out.append(node)
        elif isinstance(node, Pairs):
            for key, member in reversed(node):
                stack.append(member)
                if with_keys:
                    stack.append(key)
        elif isinstance(node, list):
            stack.extend(reversed(node))
    return out


def header_values(headers, name):
    """Each occurrence of a header, re-decoded from latin-1 wire bytes as UTF-8."""
    return [
        value.encode("latin-1", "replace").decode("utf-8", "replace")
        for value in headers.get_all(name) or []
    ]


def body_inputs(headers, body: bytes, policy) -> list:
    if not policy.inspection:
        return [body.decode("utf-8", "replace")]
    if not body:
        return []
    encoding = (headers.get("Content-Encoding") or "").strip().lower()
    if encoding and encoding != "identity":
        raise unsupported()
    media_type = (headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
    if media_type not in ("application/json", "application/x-www-form-urlencoded", "text/plain"):
        raise unsupported()
    try:
        text = body.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise invalid() from None
    if media_type == "application/json":
        try:
            return json_strings(parse_strict_json(text), with_keys=False)
        except ValueError:
            raise invalid() from None
    if media_type == "application/x-www-form-urlencoded":
        return decode_pairs(body, bare_is_value=False)
    return [text]


def inspection_inputs(target: Target, headers, body: bytes, policy) -> list:
    if not policy.normalization:
        inputs = [target.raw.decode("utf-8", "replace")]
    else:
        inputs = [target.path]
        if target.has_query:
            inputs.extend(decode_pairs(target.raw_query, bare_is_value=True))
        for name in policy.inspect_headers:
            inputs.extend(header_values(headers, name))
    inputs.extend(body_inputs(headers, body, policy))
    if policy.normalization:
        inputs = [canonical(value) for value in inputs]
    return inputs
