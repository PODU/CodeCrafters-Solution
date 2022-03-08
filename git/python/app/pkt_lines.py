"""Git's pkt-line framing.

Four hex digits give the length (including those four digits), then the data.
"0000" is a flush packet that marks the end of a section, and it carries no data.
"""

from .repository import GitError

FLUSH = b"0000"


class PktLineReader:
    def __init__(self, data: bytes):
        self.data = data
        self.position = 0

    def has_more(self) -> bool:
        return self.position + 4 <= len(self.data)

    def next(self) -> bytes | None:
        """The next line's data, or None for a flush packet."""
        try:
            length = int(self.data[self.position : self.position + 4], 16)
        except ValueError as e:
            raise GitError(f"malformed pkt-line at byte {self.position}") from e
        if length == 0:
            self.position += 4
            return None
        if length < 4 or self.position + length > len(self.data):
            raise GitError(f"malformed pkt-line at byte {self.position}")
        line = self.data[self.position + 4 : self.position + length]
        self.position += length
        return line

    def rest(self) -> bytes:
        """Whatever comes after the lines read so far. The packfile, after the upload-pack NAK."""
        return self.data[self.position :]


def pkt_line(text: str) -> bytes:
    data = text.encode()
    return f"{len(data) + 4:04x}".encode() + data
