"""A small HTTP/1.1 client over raw sockets.

http.client's timeout applies per socket operation, so a peer trickling one
byte at a time can outlive any intended deadline. This client takes an
absolute monotonic deadline for the whole exchange and keeps exact control
over the header bytes it sends and receives.
"""

import socket
import time


class Truncated(Exception):
    """The connection failed or ended before the full response arrived."""


class TooLarge(Exception):
    """The response body exceeded the caller's byte limit."""


class Response:
    def __init__(self, status, reason, headers, body):
        self.status = status
        self.reason = reason
        self.headers = headers  # [(name, value)] as latin-1 strings, in order
        self.body = body

    def header(self, name):
        name = name.lower()
        for key, value in self.headers:
            if key.lower() == name:
                return value
        return None


class _Reader:
    def __init__(self, sock, deadline):
        self.sock = sock
        self.deadline = deadline
        self.buffer = b""
        self.eof = False

    def _fill(self):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise Truncated("deadline exceeded")
        self.sock.settimeout(remaining)
        try:
            chunk = self.sock.recv(65536)
        except OSError as error:
            raise Truncated(str(error)) from None
        if not chunk:
            self.eof = True
        self.buffer += chunk

    def read_until(self, marker, limit=1 << 20):
        while marker not in self.buffer:
            if self.eof or len(self.buffer) > limit:
                raise Truncated("incomplete response head")
            self._fill()
        head, _, self.buffer = self.buffer.partition(marker)
        return head

    def read_exact(self, size):
        while len(self.buffer) < size:
            if self.eof:
                raise Truncated("body shorter than declared")
            self._fill()
        data, self.buffer = self.buffer[:size], self.buffer[size:]
        return data

    def read_to_eof(self, limit):
        while not self.eof:
            if limit is not None and len(self.buffer) > limit:
                break
            self._fill()
        data, self.buffer = self.buffer, b""
        return data


def exchange(host, port, request: bytes, deadline: float, max_body=None, no_body=False):
    """Send a complete request and read one complete response.

    max_body limits how many body bytes are accepted (TooLarge beyond it).
    """
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise Truncated("deadline exceeded")
    try:
        sock = socket.create_connection((host, port), timeout=remaining)
    except OSError as error:
        raise Truncated(str(error)) from None
    try:
        try:
            sock.settimeout(max(deadline - time.monotonic(), 0.001))
            sock.sendall(request)
        except OSError as error:
            raise Truncated(str(error)) from None
        reader = _Reader(sock, deadline)
        while True:
            head = reader.read_until(b"\r\n\r\n").decode("latin-1")
            lines = head.split("\r\n")
            parts = lines[0].split(" ", 2)
            if len(parts) < 2 or not parts[0].startswith("HTTP/") or not parts[1].isdigit():
                raise Truncated("malformed status line")
            status = int(parts[1])
            reason = parts[2] if len(parts) > 2 else ""
            if 100 <= status < 200 and status != 101:
                continue  # skip interim responses
            break
        headers = []
        for line in lines[1:]:
            if ":" not in line:
                continue
            name, _, value = line.partition(":")
            headers.append((name.strip(), value.strip()))
        response = Response(status, reason, headers, b"")
        if no_body or status in (204, 304) or 100 <= status < 200:
            return response
        encoding = (response.header("Transfer-Encoding") or "").lower()
        length = response.header("Content-Length")
        if "chunked" in encoding:
            response.body = _read_chunked(reader, max_body)
        elif length is not None:
            try:
                size = int(length)
            except ValueError:
                raise Truncated("invalid Content-Length") from None
            if max_body is not None and size > max_body:
                # Accept at most max_body + 1 bytes before deciding.
                data = reader.read_to_eof(max_body)
                if len(data) > max_body:
                    raise TooLarge()
                raise Truncated("body shorter than declared")
            response.body = reader.read_exact(size)
        else:
            data = reader.read_to_eof(max_body)
            if max_body is not None and len(data) > max_body:
                raise TooLarge()
            response.body = data
        return response
    finally:
        sock.close()


def _read_chunked(reader, max_body):
    body = b""
    while True:
        line = reader.read_until(b"\r\n").split(b";", 1)[0].strip()
        try:
            size = int(line, 16)
        except ValueError:
            raise Truncated("invalid chunk size") from None
        if size == 0:
            reader.read_until(b"\r\n")  # trailer terminator (no trailers expected)
            return body
        body += reader.read_exact(size)
        reader.read_exact(2)
        if max_body is not None and len(body) > max_body:
            raise TooLarge()
