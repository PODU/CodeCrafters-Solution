import re
from dataclasses import dataclass
from typing import BinaryIO

MAX_LINE = 8 * 1024
MAX_HEADERS = 100
MAX_BODY = 16 * 1024 * 1024

# What Java's Long.parseLong / Integer.parseInt accept: an optional sign, then digits.
_DECIMAL = re.compile(r"[+-]?[0-9]+")
_HEX = re.compile(r"[+-]?[0-9a-fA-F]+")


class BadRequest(Exception):
    """The request was malformed. status is the error to answer with, usually 400."""

    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


@dataclass(frozen=True)
class Request:
    """One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive."""

    method: str
    target: str
    version: str
    headers: dict[str, str]
    body: bytes

    def header(self, name: str) -> str | None:
        return self.headers.get(name.lower())

    @property
    def path(self) -> str:
        """The path part of the target, without any "?query"."""
        return self.target.split("?", 1)[0]

    def keep_alive(self) -> bool:
        """
        Should the connection stay open after this request? HTTP/1.1 keeps it
        open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
        """
        tokens = (self.header("Connection") or "").lower()
        if self.version == "HTTP/1.0":
            return "keep-alive" in tokens
        return "close" not in tokens

    @staticmethod
    def read(reader: BinaryIO) -> "Request | None":
        """Reads the next request, or returns None if the client closed the connection cleanly between requests."""
        request_line = _read_line(reader)
        # Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
        while request_line == "":
            request_line = _read_line(reader)
        if request_line is None:
            return None

        parts = request_line.split(" ")
        while parts and parts[-1] == "":
            parts.pop()  # like Java's split, trailing empty pieces don't count
        if len(parts) != 3 or not parts[0] or not parts[1]:
            raise BadRequest(400, f"bad request line: {request_line}")
        method, target, version = parts
        if version not in ("HTTP/1.1", "HTTP/1.0"):
            raise BadRequest(505, f"unsupported version {version}")

        headers: dict[str, str] = {}
        while True:
            line = _read_line(reader)
            if line is None:
                raise BadRequest(400, "connection closed in the middle of the headers")
            if line == "":
                break  # a blank line ends the headers
            if len(headers) >= MAX_HEADERS:
                raise BadRequest(431, "too many headers")
            colon = line.find(":")
            if colon <= 0:
                raise BadRequest(400, f"bad header line: {line}")
            name = line[:colon].strip().lower()
            value = line[colon + 1 :].strip()
            # A repeated header is the same as one header with the values joined by commas.
            headers[name] = f"{headers[name]}, {value}" if name in headers else value

        return Request(method, target, version, headers, _read_body(reader, headers))


def _read_body(reader: BinaryIO, headers: dict[str, str]) -> bytes:
    transfer_encoding = headers.get("transfer-encoding")
    if transfer_encoding is not None:
        if transfer_encoding.lower() != "chunked":
            raise BadRequest(501, f"unsupported transfer encoding {transfer_encoding}")
        return _read_chunked(reader)

    content_length = headers.get("content-length")
    if content_length is None:
        return b""
    if not _DECIMAL.fullmatch(content_length) or int(content_length) < 0:
        raise BadRequest(400, f"bad Content-Length: {content_length}")
    length = int(content_length)
    if length > MAX_BODY:
        raise BadRequest(413, "body too big")
    body = reader.read(length)
    if len(body) < length:
        raise BadRequest(400, "connection closed before the whole body arrived")
    return body


def _read_chunked(reader: BinaryIO) -> bytes:
    """Chunked bodies are a series of "<size in hex>\\r\\n<data>\\r\\n", ending with a chunk of size 0."""
    body = bytearray()
    while True:
        size_line = _read_line(reader)
        if size_line is None:
            raise BadRequest(400, "connection closed in the middle of a chunked body")
        # Chunk extensions can follow the size after a ";"; they're ignored.
        hex_size = size_line.split(";", 1)[0].strip()
        if not _HEX.fullmatch(hex_size):
            raise BadRequest(400, f"bad chunk size: {size_line}")
        size = int(hex_size, 16)
        if size < 0 or len(body) + size > MAX_BODY:
            raise BadRequest(413, "body too big")
        if size == 0:
            # Optional trailer headers follow the last chunk, up to a blank line.
            trailer = _read_line(reader)
            while trailer:
                trailer = _read_line(reader)
            return bytes(body)
        chunk = reader.read(size)
        if len(chunk) < size:
            raise BadRequest(400, "connection closed in the middle of a chunk")
        body += chunk
        _read_line(reader)  # the CRLF after each chunk's data


def _read_line(reader: BinaryIO) -> str | None:
    """
    Reads one line, without its line ending. Lines should end in CRLF, but a bare
    LF is accepted too. Returns None at the end of the stream if nothing was read.
    """
    # One byte past the limit is enough to tell an over-long line from one that fits.
    line = reader.readline(MAX_LINE + 1)
    if not line:
        return None
    if line.endswith(b"\n"):
        line = line[:-1]
    elif len(line) > MAX_LINE:
        raise BadRequest(431, "line too long")
    else:
        raise BadRequest(400, "connection closed in the middle of a line")
    if line.endswith(b"\r"):
        line = line[:-1]
    return line.decode("iso-8859-1")
