import gzip
import socket
from typing import Self

REASONS = {
    200: "OK",
    201: "Created",
    400: "Bad Request",
    403: "Forbidden",
    404: "Not Found",
    405: "Method Not Allowed",
    413: "Content Too Large",
    431: "Request Header Fields Too Large",
    500: "Internal Server Error",
    501: "Not Implemented",
    505: "HTTP Version Not Supported",
}


class Response:
    """An HTTP response, built up and then written out in one go."""

    def __init__(self, status: int) -> None:
        self.status = status
        self._headers: dict[str, str] = {}
        self._body = b""

    @classmethod
    def text(cls, text: str) -> Self:
        # text comes from the request, which is read as ISO-8859-1 (one char per byte), so
        # encoding it the same way sends back exactly the bytes the client sent.
        return cls(200).body("text/plain", text.encode("iso-8859-1"))

    def header(self, name: str, value: str) -> Self:
        self._headers[name] = value
        return self

    def body(self, content_type: str, content: bytes) -> Self:
        self._headers["Content-Type"] = content_type
        self._body = content
        return self

    def gzip(self) -> Self:
        """Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size."""
        self._body = gzip.compress(self._body)
        self._headers["Content-Encoding"] = "gzip"
        return self

    def has_body(self) -> bool:
        return len(self._body) > 0

    def write_to(self, connection: socket.socket, include_body: bool) -> None:
        """A response to HEAD gets the same headers as GET would, but no body."""
        head = f"HTTP/1.1 {self.status} {REASONS.get(self.status, 'Unknown')}\r\n"
        for name, value in self._headers.items():
            head += f"{name}: {value}\r\n"
        # Content-Length is always sent, even when it's 0. Without it, a client on a
        # kept-alive connection can't tell where this response ends and the next begins.
        head += f"Content-Length: {len(self._body)}\r\n\r\n"
        data = head.encode("iso-8859-1", errors="replace")
        connection.sendall(data + self._body if include_body else data)
