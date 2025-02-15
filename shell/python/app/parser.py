"""Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and > operators.

Expansion happens during parsing because whether a value is split into words depends
on the quotes around it.
"""

import re
from dataclasses import dataclass, field
from typing import Callable, Optional

NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def is_valid_name(name: str) -> bool:
    return NAME.fullmatch(name) is not None


def _is_name_char(c: str) -> bool:
    return c == "_" or ("a" <= c <= "z") or ("A" <= c <= "Z") or ("0" <= c <= "9")


@dataclass
class Redirection:
    fd: int  # 1 for stdout, 2 for stderr
    target: str
    append: bool


@dataclass
class Command:
    argv: list = field(default_factory=list)
    redirections: list = field(default_factory=list)


@dataclass
class ParsedLine:
    commands: list
    background: bool


class ShellSyntaxError(Exception):
    def __init__(self, token: str):
        super().__init__(token)
        self.token = token


class _Parser:
    def __init__(self, text: str, lookup: Callable[[str], Optional[str]]):
        self.text = text
        self.lookup = lookup
        self.pos = 0
        self.word: list = []
        self.in_word = False
        self.plain = True  # the current word has no quotes, escapes or expansions
        self.commands: list = []
        self.current = Command()
        self.has_content = False
        self.expecting_target = False
        self.target_fd = 1
        self.target_append = False
        self.background = False

    def parse(self) -> ParsedLine:
        text = self.text
        while self.pos < len(text):
            c = text[self.pos]
            if c == "'":
                self.single_quoted()
            elif c == '"':
                self.double_quoted()
            elif c == "\\":
                self.escape()
            elif c == "$":
                self.expansion(quoted=False)
            elif c == "|":
                self.pipe()
            elif c == "&":
                self.ampersand()
            elif c == ">":
                self.redirection()
            elif c == "~":
                self.tilde()
            else:
                if c.isspace():
                    self.end_word()
                else:
                    self.start_word()
                    self.word.append(c)
                self.pos += 1

        self.end_word()
        if self.expecting_target:
            raise ShellSyntaxError("newline")
        if self.has_content:
            self.end_command()
        elif self.commands:
            raise ShellSyntaxError("newline")  # the line ended right after a |
        return ParsedLine(self.commands, self.background)

    def single_quoted(self):
        self.start_quoted_word()
        close = self.text.find("'", self.pos + 1)
        end = len(self.text) if close < 0 else close
        self.word.append(self.text[self.pos + 1:end])
        self.pos = end + 1

    def double_quoted(self):
        self.start_quoted_word()
        self.pos += 1
        text = self.text
        while self.pos < len(text) and text[self.pos] != '"':
            c = text[self.pos]
            if c == "\\" and self.pos + 1 < len(text) and text[self.pos + 1] in '"\\$`\n':
                self.word.append(text[self.pos + 1])
                self.pos += 2
            elif c == "$":
                self.expansion(quoted=True)
            else:
                self.word.append(c)
                self.pos += 1
        self.pos += 1

    def escape(self):
        self.start_quoted_word()
        if self.pos + 1 < len(self.text):
            self.word.append(self.text[self.pos + 1])
        self.pos += 2

    def expansion(self, quoted: bool):
        """$NAME and ${NAME}. Anything else starting with $ is just a dollar sign."""
        text = self.text
        if self.pos + 1 < len(text) and text[self.pos + 1] == "{":
            start = self.pos + 2
            end = text.find("}", start)
            following = end + 1
        else:
            start = end = self.pos + 1
            while end < len(text) and _is_name_char(text[end]):
                end += 1
            following = end

        if end < 0 or not is_valid_name(text[start:end]):
            if not quoted:
                self.start_word()
            self.word.append("$")
            self.pos += 1
            return

        value = self.lookup(text[start:end])
        self.pos = following
        self.plain = False
        self.has_content = True
        if value is None:
            return  # an unset name adds nothing, not even an empty word
        if quoted:
            self.word.append(value)
            return
        for c in value:  # unquoted values are split into words
            if c.isspace():
                self.end_word()
            else:
                self.start_word()
                self.word.append(c)
        self.plain = False

    def pipe(self):
        self.end_word()
        if self.expecting_target or not self.has_content:
            raise ShellSyntaxError("|")
        self.end_command()
        self.pos += 1

    def ampersand(self):
        self.end_word()
        # There's no && or mid-line &, so the only legal place is the very end.
        if self.expecting_target or not self.has_content or self.text[self.pos + 1:].strip():
            raise ShellSyntaxError("&")
        self.background = True
        self.pos = len(self.text)

    def redirection(self):
        fd = 1
        # The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        # `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
        if self.in_word and self.plain and "".join(self.word) in ("1", "2"):
            fd = int(self.word[0])
            self.word = []
            self.in_word = False
        self.end_word()
        if self.expecting_target:
            raise ShellSyntaxError(">")
        append = self.pos + 1 < len(self.text) and self.text[self.pos + 1] == ">"
        self.pos += 2 if append else 1
        self.expecting_target = True
        self.target_fd = fd
        self.target_append = append
        self.has_content = True

    def tilde(self):
        nxt = self.text[self.pos + 1] if self.pos + 1 < len(self.text) else ""
        stands_alone = nxt == "" or nxt == "/" or nxt.isspace()
        home = self.lookup("HOME")
        if not self.in_word and stands_alone and home is not None:
            self.start_quoted_word()
            self.word.append(home)
        else:
            self.start_word()
            self.word.append("~")
        self.pos += 1

    def start_word(self):
        if not self.in_word:
            self.in_word = True
            self.plain = True
        self.has_content = True

    def start_quoted_word(self):
        self.start_word()
        self.plain = False

    def end_word(self):
        if not self.in_word:
            return
        text = "".join(self.word)
        if self.expecting_target:
            self.current.redirections.append(Redirection(self.target_fd, text, self.target_append))
            self.expecting_target = False
        else:
            self.current.argv.append(text)
        self.word = []
        self.in_word = False

    def end_command(self):
        self.commands.append(self.current)
        self.current = Command()
        self.has_content = False


def parse(line: str, lookup: Callable[[str], Optional[str]]) -> ParsedLine:
    return _Parser(line, lookup).parse()
