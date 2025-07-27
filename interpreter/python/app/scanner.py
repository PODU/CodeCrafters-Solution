"""Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end."""
from .reporter import Reporter
from .tokens import Token, TokenType as T

KEYWORDS = {
    "and": T.AND, "class": T.CLASS, "else": T.ELSE, "false": T.FALSE, "for": T.FOR, "fun": T.FUN,
    "if": T.IF, "nil": T.NIL, "or": T.OR, "print": T.PRINT, "return": T.RETURN, "super": T.SUPER,
    "this": T.THIS, "true": T.TRUE, "var": T.VAR, "while": T.WHILE,
}

SINGLE = {
    "(": T.LEFT_PAREN, ")": T.RIGHT_PAREN, "{": T.LEFT_BRACE, "}": T.RIGHT_BRACE, ",": T.COMMA,
    ".": T.DOT, "-": T.MINUS, "+": T.PLUS, ";": T.SEMICOLON, "*": T.STAR,
}

# A character that may be followed by "=": (type alone, type with "=").
WITH_EQUAL = {
    "!": (T.BANG, T.BANG_EQUAL), "=": (T.EQUAL, T.EQUAL_EQUAL),
    "<": (T.LESS, T.LESS_EQUAL), ">": (T.GREATER, T.GREATER_EQUAL),
}


def is_digit(c: str) -> bool:
    return "0" <= c <= "9"


def is_alpha(c: str) -> bool:
    return "a" <= c <= "z" or "A" <= c <= "Z" or c == "_"


class Scanner:
    def __init__(self, source: str, reporter: Reporter):
        self.source = source
        self.reporter = reporter
        self.tokens: list[Token] = []
        self.start = 0
        self.current = 0
        self.line = 1

    def scan_tokens(self) -> list[Token]:
        while not self._at_end():
            self.start = self.current
            self._scan_token()
        self.tokens.append(Token(T.EOF, "", None, self.line))
        return self.tokens

    def _scan_token(self):
        c = self._advance()
        if c in SINGLE:
            self._add(SINGLE[c])
        elif c in WITH_EQUAL:
            alone, with_equal = WITH_EQUAL[c]
            self._add(with_equal if self._match("=") else alone)
        elif c == "/":
            if self._match("/"):
                while self._peek() != "\n" and not self._at_end():
                    self._advance()  # a comment runs to the end of the line
            else:
                self._add(T.SLASH)
        elif c in " \r\t":
            pass
        elif c == "\n":
            self.line += 1
        elif c == '"':
            self._string()
        elif is_digit(c):
            self._number()
        elif is_alpha(c):
            self._identifier()
        else:
            self.reporter.error_at_line(self.line, "Unexpected character: " + c)

    def _string(self):
        while self._peek() != '"' and not self._at_end():
            if self._peek() == "\n":
                self.line += 1  # strings may span lines
            self._advance()
        if self._at_end():
            self.reporter.error_at_line(self.line, "Unterminated string.")
            return
        self._advance()  # the closing quote
        self._add(T.STRING, self.source[self.start + 1:self.current - 1])

    def _number(self):
        while is_digit(self._peek()):
            self._advance()
        # A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
        if self._peek() == "." and is_digit(self._peek_next()):
            self._advance()
            while is_digit(self._peek()):
                self._advance()
        self._add(T.NUMBER, float(self.source[self.start:self.current]))

    def _identifier(self):
        while is_alpha(self._peek()) or is_digit(self._peek()):
            self._advance()
        self._add(KEYWORDS.get(self.source[self.start:self.current], T.IDENTIFIER))

    def _match(self, expected: str) -> bool:
        if self._at_end() or self.source[self.current] != expected:
            return False
        self.current += 1
        return True

    def _peek(self) -> str:
        return "\0" if self._at_end() else self.source[self.current]

    def _peek_next(self) -> str:
        return "\0" if self.current + 1 >= len(self.source) else self.source[self.current + 1]

    def _advance(self) -> str:
        c = self.source[self.current]
        self.current += 1
        return c

    def _at_end(self) -> bool:
        return self.current >= len(self.source)

    def _add(self, type_: T, literal: object = None):
        self.tokens.append(Token(type_, self.source[self.start:self.current], literal, self.line))
