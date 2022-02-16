<?php

declare(strict_types=1);

/** Reads big-endian numbers and SQLite varints out of a byte string, moving forward as it goes. */
final class Cursor
{
    public function __construct(public readonly string $data, public int $position)
    {
    }

    public function u8(): int
    {
        return ord($this->data[$this->position++]);
    }

    public function u16(): int
    {
        return ($this->u8() << 8) | $this->u8();
    }

    public function u32(): int
    {
        return ($this->u16() << 16) | $this->u16();
    }

    /** A signed big-endian integer of 1 to 8 bytes, as used in records. */
    public function signed(int $bytes): int
    {
        $value = $this->u8();
        if ($value >= 0x80) {
            $value -= 0x100; // the first byte keeps its sign
        }
        for ($i = 1; $i < $bytes; $i++) {
            $value = ($value << 8) | $this->u8();
        }
        return $value;
    }

    public function float64(): float
    {
        return unpack('E', $this->take(8))[1];
    }

    /**
     * A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
     * uses its high bit to say "more follows". A ninth byte, if there is one,
     * gives all 8 of its bits.
     */
    public function varint(): int
    {
        $value = 0;
        for ($i = 0; $i < 8; $i++) {
            $b = $this->u8();
            $value = ($value << 7) | ($b & 0x7F);
            if (($b & 0x80) === 0) {
                return $value;
            }
        }
        // PHP ints are 64 bits, so this wraps around just like Java's long.
        return ($value << 8) | $this->u8();
    }

    public function take(int $length): string
    {
        if ($this->position + $length > strlen($this->data)) {
            throw new UnexpectedValueException('read runs past the end of the data');
        }
        $bytes = substr($this->data, $this->position, $length);
        $this->position += $length;
        return $bytes;
    }
}
