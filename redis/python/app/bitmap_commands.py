"""Bitmaps aren't a type of their own.

They're ordinary strings read and written one bit at a time, and bit 0 is the
highest bit of the first byte.
"""

from . import resp
from .errors import CommandError, WrongArgumentCount
from .parsing import parse_long

# Real Redis stops at 512MB strings, which is 2^32 bits.
MAX_OFFSET = (1 << 32) - 1
INT_MAX = (1 << 31) - 1


class BitmapCommands:
    def __init__(self, db):
        self._db = db

    def register(self, handlers: dict) -> None:
        handlers["SETBIT"] = self._set_bit
        handlers["GETBIT"] = self._get_bit
        handlers["STRLEN"] = lambda client, args: resp.integer(len(self._bytes_of(args[1])))
        handlers["BITCOUNT"] = self._bit_count
        handlers["BITOP"] = self._bit_op

    def _set_bit(self, client, args):
        key = args[1]
        offset = parse_offset(args[2])
        bit = args[3]
        if bit not in ("0", "1"):
            raise CommandError("ERR bit is not an integer or out of range")

        data = bytearray(self._bytes_of(key))
        index = offset >> 3
        if index >= len(data):
            data.extend(bytes(index + 1 - len(data)))  # new bytes come in as zeros
        mask = 0x80 >> (offset & 7)
        previous = 1 if data[index] & mask else 0
        if bit == "1":
            data[index] |= mask
        else:
            data[index] &= ~mask & 0xFF
        self._db.put(key, resp.to_str(bytes(data)))
        return resp.integer(previous)

    def _get_bit(self, client, args):
        data = self._bytes_of(args[1])
        offset = parse_offset(args[2])
        index = offset >> 3
        if index >= len(data):
            return resp.integer(0)
        return resp.integer(1 if data[index] & (0x80 >> (offset & 7)) else 0)

    def _bit_count(self, client, args):
        data = self._bytes_of(args[1])
        start, end = 0, len(data) - 1
        if len(args) >= 4:
            # Byte positions, inclusive, and negative ones count back from the end.
            start = clamp(parse_long(args[2]), len(data))
            end = min(clamp(parse_long(args[3]), len(data)), len(data) - 1)
        if start > end:
            return resp.integer(0)
        return resp.integer(sum(bin(b).count("1") for b in data[start:end + 1]))

    def _bit_op(self, client, args):
        operation = args[1].upper()
        destination = args[2]
        sources = args[3:]
        if not sources:
            raise WrongArgumentCount()
        if operation == "NOT" and len(sources) != 1:
            raise CommandError("ERR BITOP NOT must be called with a single source key.")

        inputs = [self._bytes_of(source) for source in sources]
        length = max(len(data) for data in inputs)
        # Shorter inputs act as if they were padded out with zero bytes.
        padded = [data.ljust(length, b"\0") for data in inputs]
        result = bytearray(padded[0])
        if len(padded) > 1 and length > 0:
            if operation not in ("AND", "OR", "XOR"):
                raise CommandError("ERR syntax error")
            for data in padded[1:]:
                for i in range(length):
                    if operation == "AND":
                        result[i] &= data[i]
                    elif operation == "OR":
                        result[i] |= data[i]
                    else:
                        result[i] ^= data[i]
        if operation == "NOT":
            result = bytearray(~b & 0xFF for b in result)

        if length == 0:
            self._db.remove(destination)
        else:
            self._db.put(destination, resp.to_str(bytes(result)))
            self._db.expire_at(destination, None)
        return resp.integer(length)

    def _bytes_of(self, key: str) -> bytes:
        value = self._db.get(key, str)
        return b"" if value is None else resp.to_bytes(value)


def clamp(index: int, length: int) -> int:
    if index < 0:
        index += length
    return max(0, min(index, INT_MAX))


def parse_offset(text: str) -> int:
    try:
        offset = parse_long(text)
    except Exception:
        offset = -1
    if 0 <= offset <= MAX_OFFSET:
        return offset
    raise CommandError("ERR bit offset is not an integer or out of range")
