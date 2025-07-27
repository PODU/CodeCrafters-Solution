"""Prints compile and runtime errors in the format the tests expect, and remembers whether there were any."""
import sys

from .tokens import Token, TokenType


class LoxRuntimeError(Exception):
    """An error while the program runs. The token gives the line number for the report."""

    def __init__(self, token: Token, message: str):
        super().__init__(message)
        self.token = token
        self.message = message


class Reporter:
    def __init__(self):
        self.had_error = False

    def error_at_line(self, line: int, message: str):
        self._report(line, "", message)

    def error(self, token: Token, message: str):
        where = " at end" if token.type == TokenType.EOF else " at '%s'" % token.lexeme
        self._report(token.line, where, message)

    @staticmethod
    def runtime_error(error: LoxRuntimeError):
        print("%s\n[line %d]" % (error.message, error.token.line), file=sys.stderr)

    def _report(self, line: int, where: str, message: str):
        print("[line %d] Error%s: %s" % (line, where, message), file=sys.stderr)
        self.had_error = True
