"""Bencode, the format torrent files and trackers use. Decoded values are:

    strings      -> bytes (they're often binary, like piece hashes)
    integers     -> int
    lists        -> list
    dictionaries -> dict with bytes keys, so every byte of a key survives

Encoding writes dictionary keys in byte order, so re-encoding a decoded value
gives back the exact bytes. The info hash depends on that.
"""


def decode(data: bytes):
    value, end = decode_prefix(data)
    if end != len(data):
        raise ValueError(f"trailing data after bencoded value at byte {end}")
    return value


def decode_prefix(data: bytes):
    """Like decode, but allows trailing bytes and returns (value, end). Some messages have raw data after the value."""
    return _Decoder(data).next_with_end()


class _Decoder:
    def __init__(self, data: bytes) -> None:
        self.data = data
        self.position = 0

    def next_with_end(self):
        return self._next(), self.position

    def _peek(self) -> int:
        if self.position >= len(self.data):
            raise ValueError("unexpected end of bencoded data")
        return self.data[self.position]

    def _next(self):
        kind = self._peek()
        if kind == ord("i"):
            self.position += 1
            return int(self._read_until(b"e"))
        if kind == ord("l"):
            self.position += 1
            items = []
            while self._peek() != ord("e"):
                items.append(self._next())
            self.position += 1
            return items
        if kind == ord("d"):
            self.position += 1
            dictionary = {}
            while self._peek() != ord("e"):
                key = self._next()
                if not isinstance(key, bytes):
                    raise ValueError(f"dictionary key isn't a string at position {self.position}")
                dictionary[key] = self._next()
            self.position += 1
            return dictionary
        if ord("0") <= kind <= ord("9"):
            length = int(self._read_until(b":"))
            if self.position + length > len(self.data):
                raise ValueError("string runs past the end of the data")
            string = self.data[self.position:self.position + length]
            self.position += length
            return bytes(string)
        raise ValueError(f"unexpected byte '{chr(kind)}' at position {self.position}")

    def _read_until(self, terminator: bytes) -> str:
        end = self.data.find(terminator, self.position)
        if end < 0:
            raise ValueError("unexpected end of bencoded data")
        text = self.data[self.position:end].decode("ascii")
        self.position = end + 1
        return text


def encode(value) -> bytes:
    out = bytearray()
    _write(value, out)
    return bytes(out)


def _key_bytes(key) -> bytes:
    return key.encode("latin-1") if isinstance(key, str) else key


def _write(value, out: bytearray) -> None:
    match value:
        case bytes() | bytearray():
            out += f"{len(value)}:".encode("ascii")
            out += value
        case str():
            _write(value.encode("latin-1"), out)
        case bool():
            raise ValueError("can't bencode a bool")
        case int():
            out += f"i{value}e".encode("ascii")
        case list() | tuple():
            out += b"l"
            for item in value:
                _write(item, out)
            out += b"e"
        case dict():
            out += b"d"
            # Bencode wants keys in byte order.
            entries = sorted(((_key_bytes(k), v) for k, v in value.items()), key=lambda entry: entry[0])
            for key, item in entries:
                _write(key, out)
                _write(item, out)
            out += b"e"
        case _:
            raise ValueError(f"can't bencode a {type(value).__name__}")
