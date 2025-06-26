"""Kafka's primitive types. Everything is big-endian.

"Compact" types belong to the newer flexible versions: their lengths are
unsigned varints holding length + 1, so 0 can mean null.
"""

from __future__ import annotations

import struct
import uuid as _uuid

_INT8 = struct.Struct(">b")
_INT16 = struct.Struct(">h")
_INT32 = struct.Struct(">i")
_INT64 = struct.Struct(">q")


class WireReader:
    def __init__(self, data: bytes, offset: int = 0, end: int | None = None):
        self.data = data
        self.position = offset
        self.end = len(data) if end is None else end

    def _unpack(self, fmt: struct.Struct) -> int:
        if self.position + fmt.size > self.end:
            raise EOFError("message ended unexpectedly")
        (value,) = fmt.unpack_from(self.data, self.position)
        self.position += fmt.size
        return value

    def int8(self) -> int:
        return self._unpack(_INT8)

    def int16(self) -> int:
        return self._unpack(_INT16)

    def int32(self) -> int:
        return self._unpack(_INT32)

    def int64(self) -> int:
        return self._unpack(_INT64)

    def bytes(self, count: int) -> bytes:
        if count < 0 or self.position + count > self.end:
            raise EOFError("message ended unexpectedly")
        value = self.data[self.position:self.position + count]
        self.position += count
        return bytes(value)

    def uuid(self) -> bytes:
        return self.bytes(16)

    def unsigned_varint(self) -> int:
        """Seven bits per byte, low bits first. The top bit says another byte follows."""
        value = shift = 0
        while True:
            b = self.bytes(1)[0]
            value |= (b & 0x7F) << shift
            if not b & 0x80:
                return value
            shift += 7

    def varint(self) -> int:
        """Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2..."""
        raw = self.unsigned_varint()
        return (raw >> 1) ^ -(raw & 1)

    def nullable_string(self) -> str | None:
        """The old-style string: an int16 length, -1 for null."""
        length = self.int16()
        return None if length < 0 else self.bytes(length).decode()

    def compact_string(self) -> str | None:
        length = self.unsigned_varint() - 1
        return None if length < 0 else self.bytes(length).decode()

    def compact_array_length(self) -> int:
        """Number of elements in a compact array, or -1 for a null one."""
        return self.unsigned_varint() - 1

    def compact_bytes(self) -> bytes | None:
        """COMPACT_RECORDS: raw record batch bytes, possibly null."""
        length = self.unsigned_varint() - 1
        return None if length < 0 else self.bytes(length)

    def skip_tagged_fields(self) -> None:
        """Tagged fields are optional extras. We don't use any, so we just step over them."""
        for _ in range(self.unsigned_varint()):
            self.unsigned_varint()  # tag
            self.bytes(self.unsigned_varint())


class WireWriter:
    """Writes Kafka's primitive types. The mirror image of WireReader. Methods chain."""

    def __init__(self):
        self._out = bytearray()

    def int8(self, value: int) -> "WireWriter":
        self._out += _INT8.pack(value)
        return self

    def bool(self, value: bool) -> "WireWriter":
        return self.int8(1 if value else 0)

    def int16(self, value: int) -> "WireWriter":
        self._out += _INT16.pack(value)
        return self

    def int32(self, value: int) -> "WireWriter":
        self._out += _INT32.pack(value)
        return self

    def int64(self, value: int) -> "WireWriter":
        self._out += _INT64.pack(value)
        return self

    def raw(self, data: bytes) -> "WireWriter":
        self._out += data
        return self

    def uuid(self, value: bytes) -> "WireWriter":
        return self.raw(value)

    def unsigned_varint(self, value: int) -> "WireWriter":
        while value & ~0x7F:
            self._out.append((value & 0x7F) | 0x80)
            value >>= 7
        self._out.append(value)
        return self

    def compact_string(self, text: str | None) -> "WireWriter":
        if text is None:
            return self.unsigned_varint(0)
        encoded = text.encode()
        return self.unsigned_varint(len(encoded) + 1).raw(encoded)

    def compact_bytes(self, data: bytes | None) -> "WireWriter":
        """COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1."""
        if data is None:
            return self.unsigned_varint(0)
        return self.unsigned_varint(len(data) + 1).raw(data)

    def compact_array(self, items, write_item) -> "WireWriter":
        self.unsigned_varint(len(items) + 1)
        for item in items:
            write_item(item)
        return self

    def compact_int32_array(self, items) -> "WireWriter":
        return self.compact_array(items, self.int32)

    def empty_tagged_fields(self) -> "WireWriter":
        """An empty set of tagged fields, which ends every flexible-version structure."""
        return self.unsigned_varint(0)

    def to_bytes(self) -> bytes:
        return bytes(self._out)


def format_uuid(value: bytes) -> str:
    return str(_uuid.UUID(bytes=value))
