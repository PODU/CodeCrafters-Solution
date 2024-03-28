"""
The record format, which is how SQLite stores a row: a header listing each
column's "serial type", then the column values back to back.
https://www.sqlite.org/fileformat.html#record_format

Values come back as None, int, float, str or bytes.
"""

import struct

from app.cursor import Cursor

type Value = None | int | float | str | bytes


def decode(payload: bytes, text_encoding: str) -> list[Value]:
    header = Cursor(payload, 0)
    header_size = header.varint()  # this count includes the varint itself
    serial_types = []
    while header.position < header_size:
        serial_types.append(header.varint())

    body = Cursor(payload, header_size)
    return [_read_value(body, serial_type, text_encoding) for serial_type in serial_types]


# The number of bytes in each integer serial type.
_INTEGER_SIZES = {1: 1, 2: 2, 3: 3, 4: 4, 5: 6, 6: 8}


def _read_value(body: Cursor, serial_type: int, text_encoding: str) -> Value:
    match serial_type:
        case 0:
            return None
        case 1 | 2 | 3 | 4 | 5 | 6:
            return body.signed(_INTEGER_SIZES[serial_type])
        case 7:
            return struct.unpack(">d", body.take(8))[0]
        case 8:
            return 0  # the constants 0 and 1 take no space in the body at all
        case 9:
            return 1
        case 10 | 11:
            raise ValueError(f"reserved serial type {serial_type}")
    # From 12 up: even numbers are blobs, odd numbers are text.
    if serial_type % 2 == 0:
        return body.take((serial_type - 12) // 2)
    return body.take((serial_type - 13) // 2).decode(text_encoding, "replace")
