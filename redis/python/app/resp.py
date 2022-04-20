"""The Redis wire format: building replies and reading commands.

Strings in this server are Latin-1, where every char is exactly one byte.
Clients can send any bytes at all, and this way they come back out untouched.
"""

import re
from typing import BinaryIO, Iterable, Optional

from .parsing import parse_int


def to_bytes(text: str) -> bytes:
    return text.encode("latin-1")


def to_str(data: bytes) -> str:
    return data.decode("latin-1")


def simple(text: str) -> bytes:
    return to_bytes("+" + text + "\r\n")


def error(message: str) -> bytes:
    return to_bytes("-" + message + "\r\n")


def integer(value: int) -> bytes:
    return b":%d\r\n" % value


OK = simple("OK")
NULL_BULK = b"$-1\r\n"
NULL_ARRAY = b"*-1\r\n"
EMPTY_ARRAY = b"*0\r\n"


def bulk(text: Optional[str]) -> bytes:
    if text is None:
        return NULL_BULK
    return b"$%d\r\n" % len(text) + to_bytes(text) + b"\r\n"


def array(items: Iterable[bytes]) -> bytes:
    items = list(items)
    return b"*%d\r\n" % len(items) + b"".join(items)


def bulk_array(items: Iterable[str]) -> bytes:
    """An array of bulk strings. That's also exactly how a command looks on the wire."""
    return array(bulk(item) for item in items)


def is_error(reply: Optional[bytes]) -> bool:
    return reply is not None and reply[:1] == b"-"


# Java's \s, which is narrower than Python's str.split().
_WHITESPACE = re.compile(r"[ \t\n\x0b\f\r]+")
_TRIM = "".join(chr(c) for c in range(0x21))


class RespReader:
    """Reads commands off a buffered byte stream, counting bytes for replication offsets."""

    def __init__(self, stream: BinaryIO):
        self._in = stream
        self.bytes_read = 0

    def read_command(self) -> Optional[list]:
        """The next command as a list of arguments, or None once the other side hangs up."""
        first = self._in.read(1)
        if not first:
            return None
        self.bytes_read += 1
        if first != b"*":
            # An "inline" command, which is what you get from typing into telnet or nc.
            line = to_str(first) + self.read_line()
            return [word for word in _WHITESPACE.split(line.strip(_TRIM)) if word]

        count = parse_int(self.read_line())
        args = []
        for _ in range(count):
            self._expect(b"$")
            length = parse_int(self.read_line())
            args.append(to_str(self._read_exactly(length)))
            self._read_exactly(2)
        return args

    def read_line(self) -> str:
        """One line, without its line ending."""
        line = self._in.readline()
        if not line.endswith(b"\n"):
            raise EOFError("connection closed mid-line")
        self.bytes_read += len(line)
        line = line[:-1]
        if line.endswith(b"\r"):
            line = line[:-1]
        return to_str(line)

    def read_snapshot(self) -> bytes:
        """The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing CRLF."""
        self._expect(b"$")
        return self._read_exactly(parse_int(self.read_line()))

    def _read_exactly(self, length: int) -> bytes:
        if length < 0:
            raise ValueError("negative length")
        data = self._in.read(length) if length else b""
        while len(data) < length:
            more = self._in.read(length - len(data))
            if not more:
                raise EOFError("connection closed mid-value")
            data += more
        self.bytes_read += length
        return data

    def _expect(self, expected: bytes) -> None:
        got = self._in.read(1)
        if not got:
            raise EOFError("connection closed")
        self.bytes_read += 1
        if got != expected:
            raise ValueError("protocol error: expected %r but got %r" % (expected, got))
