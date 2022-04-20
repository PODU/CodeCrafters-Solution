"""Reads RDB snapshots.

Only string values are supported, which covers the challenge. The file layout
is described at https://rdb.fnordig.de/file_format.html
"""

import os
import struct
from typing import Optional

from . import resp
from .database import now_millis

METADATA = 0xFA
RESIZE_DB = 0xFB
EXPIRE_MILLIS = 0xFC
EXPIRE_SECONDS = 0xFD
SELECT_DB = 0xFE
END = 0xFF
STRING_VALUE = 0x00


def load_rdb_file(path: str, db) -> None:
    """A missing file just means we start out empty."""
    if os.path.isfile(path):
        with open(path, "rb") as f:
            load_rdb(f.read(), db)


def load_rdb(data: bytes, db) -> None:
    _RdbReader(data).read_into(db)


class _RdbReader:
    def __init__(self, data: bytes):
        self._data = data
        self._pos = 0

    def read_into(self, db) -> None:
        if not self._take(9).startswith(b"REDIS"):
            raise ValueError("not an RDB file")

        expires_at: Optional[int] = None
        while self._pos < len(self._data):
            opcode = self._byte()
            if opcode == METADATA:
                self._read_string()  # name
                self._read_string()  # value
            elif opcode == SELECT_DB:
                self._read_length()
            elif opcode == RESIZE_DB:
                self._read_length()  # how many keys
                self._read_length()  # how many of them expire
            elif opcode == EXPIRE_SECONDS:
                expires_at = struct.unpack("<I", self._take(4))[0] * 1000
            elif opcode == EXPIRE_MILLIS:
                expires_at = struct.unpack("<q", self._take(8))[0]
            elif opcode == END:
                return  # a checksum follows, which we don't bother checking
            elif opcode == STRING_VALUE:
                key = self._read_string()
                value = self._read_string()
                if expires_at is None or expires_at > now_millis():
                    db.put(key, value)
                    db.expire_at(key, expires_at)
                expires_at = None
            else:
                raise ValueError("unsupported RDB value type %d" % opcode)

    def _take(self, count: int) -> bytes:
        if self._pos + count > len(self._data):
            raise ValueError("truncated RDB data")
        chunk = self._data[self._pos:self._pos + count]
        self._pos += count
        return chunk

    def _byte(self) -> int:
        return self._take(1)[0]

    def _read_length(self) -> int:
        """The top two bits of the first byte say how the length is stored: 6 bits, 14 bits, or 4 bytes."""
        first = self._byte()
        kind = first >> 6
        if kind == 0:
            return first & 0x3F
        if kind == 1:
            return ((first & 0x3F) << 8) | self._byte()
        if kind == 2:
            return struct.unpack(">i", self._take(4))[0]
        raise ValueError("expected a length but found encoding %d" % (first & 0x3F))

    def _read_string(self) -> str:
        if self._pos >= len(self._data):
            raise ValueError("truncated RDB data")
        first = self._data[self._pos]
        if first >> 6 == 3:
            self._pos += 1
            # Small numbers are stored as little-endian integers rather than text.
            encoding = first & 0x3F
            if encoding == 0:
                return str(struct.unpack("<b", self._take(1))[0])
            if encoding == 1:
                return str(struct.unpack("<h", self._take(2))[0])
            if encoding == 2:
                return str(struct.unpack("<i", self._take(4))[0])
            raise ValueError("LZF-compressed strings aren't supported")
        length = self._read_length()
        if length < 0:
            raise ValueError("negative length")
        return resp.to_str(self._take(length))
