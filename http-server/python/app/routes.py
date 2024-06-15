"""
The endpoints:
  GET  /                  200, empty
  GET  /echo/{text}       the text back, as text/plain
  GET  /user-agent        the User-Agent header back
  GET  /files/{name}      a file from the --directory
  POST /files/{name}      saves the body as a file in the --directory
HEAD works wherever GET does.
"""

import os

from app.request import Request
from app.response import Response

_HEX_DIGITS = "0123456789abcdefABCDEF"


class Routes:
    def __init__(self, directory: str | None) -> None:
        # None when --directory wasn't given.
        self.directory = None if directory is None else os.path.normpath(os.path.abspath(directory))

    def handle(self, request: Request) -> Response:
        path = request.path
        method = "GET" if request.method == "HEAD" else request.method

        if path == "/":
            return Response(200) if method == "GET" else _not_allowed("GET, HEAD")
        if path.startswith("/echo/"):
            return Response.text(path.removeprefix("/echo/")) if method == "GET" else _not_allowed("GET, HEAD")
        if path == "/user-agent":
            if method != "GET":
                return _not_allowed("GET, HEAD")
            return Response.text(request.header("User-Agent") or "")
        if path.startswith("/files/") and self.directory is not None:
            name = path.removeprefix("/files/")
            match method:
                case "GET":
                    return self._read_file(name)
                case "POST":
                    return self._write_file(name, request.body)
                case _:
                    return _not_allowed("GET, HEAD, POST")
        return Response(404)

    def _read_file(self, name: str) -> Response:
        file = self._resolve(name)
        if file is None or not os.path.isfile(file):
            return Response(404)
        try:
            with open(file, "rb") as f:
                return Response(200).body("application/octet-stream", f.read())
        except FileNotFoundError:  # deleted just now
            return Response(404)

    def _write_file(self, name: str, content: bytes) -> Response:
        file = self._resolve(name)
        if file is None or os.path.isdir(file):
            return Response(403)
        os.makedirs(os.path.dirname(file), exist_ok=True)
        with open(file, "wb") as f:
            f.write(content)
        return Response(201)

    def _resolve(self, name: str) -> str | None:
        """
        Maps a name from the URL to a file in the directory. Returns None for
        names that would escape it, like "../../etc/passwd".
        """
        assert self.directory is not None
        decoded = _percent_decode(name)
        if not decoded or "\0" in decoded:
            return None
        file = os.path.normpath(os.path.join(self.directory, decoded))
        # Compare whole path components, so /tmp/files2 doesn't count as inside /tmp/files.
        inside = file.startswith(os.path.join(self.directory, ""))
        return file if inside and file != self.directory else None


def _percent_decode(text: str) -> str | None:
    """
    Turns %2F and friends back into characters. Returns None if an escape is broken.
    Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
    """
    out = bytearray()
    i = 0
    while i < len(text):
        c = text[i]
        if c == "%":
            escape = text[i + 1 : i + 3]
            if len(escape) < 2 or any(d not in _HEX_DIGITS for d in escape):
                return None
            out.append(int(escape, 16))
            i += 3
        else:
            out.append(ord(c) & 0xFF)  # the target was read as ISO-8859-1, so this is the original byte
            i += 1
    return out.decode("utf-8", errors="replace")


def _not_allowed(allowed: str) -> Response:
    return Response(405).header("Allow", allowed)


def accepts_gzip(request: Request) -> bool:
    """
    Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
    A q of 0 means "not this one".
    """
    accepted = request.header("Accept-Encoding")
    if accepted is None:
        return False
    for entry in accepted.split(","):
        parts = entry.split(";")
        if parts[0].strip().lower() != "gzip":
            continue
        for parameter in parts[1:]:
            parameter = parameter.strip().lower()
            if parameter.startswith("q="):
                try:
                    return float(parameter[2:]) > 0
                except ValueError:
                    return False
        return True
    return False
