"""
Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
flat map of strings, which is all skill metadata needs. It understands:
  key: plain value         key: "double quoted\\n"      key: 'single ''quoted'''
  key: |                   key: >                       plain values that wrap
    literal lines            folded lines                 onto indented lines
Nested maps and lists are kept as their raw text.
"""

import re
from dataclasses import dataclass, field

# Whitespace here means what Java's Character.isWhitespace means, so stripping
# and blank checks behave exactly as String.strip() and String.isBlank() do.
# Python's own str.isspace() also counts a few characters Java doesn't.
_NOT_JAVA_WHITESPACE = "\x85\xa0  "


def is_whitespace(c: str) -> bool:
    return c.isspace() and c not in _NOT_JAVA_WHITESPACE


def strip(s: str) -> str:
    start, end = 0, len(s)
    while start < end and is_whitespace(s[start]):
        start += 1
    while end > start and is_whitespace(s[end - 1]):
        end -= 1
    return s[start:end]


def strip_leading(s: str) -> str:
    start = 0
    while start < len(s) and is_whitespace(s[start]):
        start += 1
    return s[start:]


def is_blank(s: str) -> bool:
    return all(is_whitespace(c) for c in s)


def lines_of(s: str) -> list[str]:
    """String.lines(): splits on \\n, \\r or \\r\\n, without a trailing empty line."""
    if not s:
        return []
    lines = re.split(r"\r\n|\r|\n", s)
    if lines[-1] == "":
        lines.pop()
    return lines


@dataclass(frozen=True)
class Frontmatter:
    fields: dict[str, str] = field(default_factory=dict)
    body: str = ""

    @staticmethod
    def parse(text: str) -> "Frontmatter":
        normalized = text.replace("\r\n", "\n")
        if normalized.startswith("﻿"):
            normalized = normalized[1:]
        lines = lines_of(normalized)
        if not lines or strip(lines[0]) != "---":
            return Frontmatter({}, strip(normalized))  # no frontmatter: it's all body
        end = -1
        for i in range(1, len(lines)):
            if strip(lines[i]) == "---":
                end = i
                break
        if end < 0:
            return Frontmatter({}, strip(normalized))
        body = strip("\n".join(lines[end + 1 :]))
        return Frontmatter(_parse_yaml(lines[1:end]), body)


def _parse_yaml(lines: list[str]) -> dict[str, str]:
    fields: dict[str, str] = {}
    i = 0
    while i < len(lines):
        line = lines[i]
        if is_blank(line) or strip_leading(line).startswith("#") or is_whitespace(line[0]):
            i += 1  # blank, a comment, or stray indentation that belongs to nothing
            continue
        colon = line.find(":")
        if colon <= 0:
            i += 1
            continue
        key = strip(line[:colon])
        value = strip(line[colon + 1 :])
        i += 1

        # Gather the indented lines that continue this key.
        start = i
        while i < len(lines) and (is_blank(lines[i]) or is_whitespace(lines[i][0])):
            i += 1
        continuation = lines[start:i]

        if value.startswith("|") or value.startswith(">"):
            fields[key] = _block_scalar(value.startswith("|"), continuation)
        elif value.startswith('"'):
            fields[key] = _double_quoted(_join_folded(value, continuation))
        elif value.startswith("'"):
            fields[key] = _single_quoted(_join_folded(value, continuation))
        else:
            fields[key] = _strip_comment(_join_folded(value, continuation))
    return fields


def _join_folded(first: str, continuation: list[str]) -> str:
    """Plain and quoted values can wrap; the line breaks fold into single spaces."""
    value = first
    for line in continuation:
        if not is_blank(line):
            value += ("" if not value else " ") + strip(line)
    return value


def _block_scalar(literal: bool, lines: list[str]) -> str:
    """"|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed."""
    indent = None
    for line in lines:
        if not is_blank(line):
            width = len(line) - len(strip_leading(line))
            indent = width if indent is None else min(indent, width)
    value = ""
    for line in lines:
        content = "" if is_blank(line) else line[indent:]
        if value:
            value += "\n" if literal or not content else " "
        value += content
    return strip(value)


def _double_quoted(raw: str) -> str:
    value = []
    i = 1
    while i < len(raw):
        c = raw[i]
        if c == '"':
            break
        if c == "\\" and i + 1 < len(raw):
            i += 1
            escaped = raw[i]
            # \" \\ \/ and anything else stand for themselves
            value.append({"n": "\n", "t": "\t", "0": "\0"}.get(escaped, escaped))
        else:
            value.append(c)
        i += 1
    return "".join(value)


def _single_quoted(raw: str) -> str:
    value = []
    i = 1
    while i < len(raw):
        c = raw[i]
        if c == "'":
            if i + 1 < len(raw) and raw[i + 1] == "'":
                value.append("'")  # '' is an escaped quote
                i += 2
                continue
            break
        value.append(c)
        i += 1
    return "".join(value)


def _strip_comment(value: str) -> str:
    """In a plain value, " #" starts a comment."""
    hash_ = value.find(" #")
    return strip(value[:hash_] if hash_ >= 0 else value)
