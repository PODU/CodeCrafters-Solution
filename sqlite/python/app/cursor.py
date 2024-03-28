class Cursor:
    """Reads big-endian numbers and SQLite varints out of a byte string, moving forward as it goes."""

    def __init__(self, data: bytes, position: int) -> None:
        self.data = data
        self.position = position

    def u8(self) -> int:
        value = self.data[self.position]
        self.position += 1
        return value

    def u16(self) -> int:
        return (self.u8() << 8) | self.u8()

    def u32(self) -> int:
        return (self.u16() << 16) | self.u16()

    def signed(self, size: int) -> int:
        """A signed big-endian integer of 1 to 8 bytes, as used in records."""
        return int.from_bytes(self.take(size), "big", signed=True)

    def varint(self) -> int:
        """
        A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
        uses its high bit to say "more follows". A ninth byte, if there is one,
        gives all 8 of its bits.
        """
        value = 0
        for _ in range(8):
            b = self.u8()
            value = (value << 7) | (b & 0x7F)
            if not b & 0x80:
                return value
        value = (value << 8) | self.u8()
        # All 64 bits are in use, so this is a two's complement number, e.g. a negative rowid.
        return value - (1 << 64) if value >= 1 << 63 else value

    def take(self, length: int) -> bytes:
        data = self.data[self.position : self.position + length]
        self.position += length
        return data
