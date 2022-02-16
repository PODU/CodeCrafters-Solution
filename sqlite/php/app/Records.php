<?php

declare(strict_types=1);

/**
 * The record format, which is how SQLite stores a row: a header listing each
 * column's "serial type", then the column values back to back.
 * https://www.sqlite.org/fileformat.html#record_format
 *
 * Values come back as null, int, float, string (text, as UTF-8) or Blob.
 */
final class Records
{
    private function __construct()
    {
    }

    /** @return list<int|float|string|Blob|null> */
    public static function decode(string $payload, string $textEncoding): array
    {
        $header = new Cursor($payload, 0);
        $headerSize = $header->varint(); // this count includes the varint itself
        $serialTypes = [];
        while ($header->position < $headerSize) {
            $serialTypes[] = $header->varint();
        }

        $body = new Cursor($payload, $headerSize);
        $values = [];
        foreach ($serialTypes as $serialType) {
            $values[] = self::readValue($body, $serialType, $textEncoding);
        }
        return $values;
    }

    private static function readValue(Cursor $body, int $serialType, string $textEncoding): int|float|string|Blob|null
    {
        return match (min($serialType, 12)) {
            0 => null,
            1 => $body->signed(1),
            2 => $body->signed(2),
            3 => $body->signed(3),
            4 => $body->signed(4),
            5 => $body->signed(6),
            6 => $body->signed(8),
            7 => $body->float64(),
            8 => 0, // the constants 0 and 1 take no space in the body at all
            9 => 1,
            10, 11 => throw new UnexpectedValueException("reserved serial type $serialType"),
            // From 12 up: even numbers are blobs, odd numbers are text.
            default => $serialType % 2 === 0
                ? new Blob($body->take(intdiv($serialType - 12, 2)))
                : self::text($body->take(intdiv($serialType - 13, 2)), $textEncoding),
        };
    }

    /**
     * Text is kept as UTF-8, whatever the file uses. UTF-16 is converted by hand
     * so this doesn't need mbstring or iconv. A lone surrogate becomes U+FFFD.
     */
    private static function text(string $bytes, string $textEncoding): string
    {
        if ($textEncoding === 'UTF-8') {
            return $bytes;
        }
        $units = array_values(unpack($textEncoding === 'UTF-16LE' ? 'v*' : 'n*', $bytes) ?: []);
        $text = '';
        $count = count($units);
        for ($i = 0; $i < $count; $i++) {
            $unit = $units[$i];
            if ($unit >= 0xD800 && $unit <= 0xDBFF && $i + 1 < $count
                    && $units[$i + 1] >= 0xDC00 && $units[$i + 1] <= 0xDFFF) {
                $codePoint = 0x10000 + (($unit - 0xD800) << 10) + ($units[++$i] - 0xDC00);
            } elseif ($unit >= 0xD800 && $unit <= 0xDFFF) {
                $codePoint = 0xFFFD;
            } else {
                $codePoint = $unit;
            }
            $text .= self::utf8($codePoint);
        }
        return $text;
    }

    private static function utf8(int $codePoint): string
    {
        if ($codePoint < 0x80) {
            return chr($codePoint);
        }
        if ($codePoint < 0x800) {
            return chr(0xC0 | $codePoint >> 6) . chr(0x80 | $codePoint & 0x3F);
        }
        if ($codePoint < 0x10000) {
            return chr(0xE0 | $codePoint >> 12) . chr(0x80 | $codePoint >> 6 & 0x3F) . chr(0x80 | $codePoint & 0x3F);
        }
        return chr(0xF0 | $codePoint >> 18) . chr(0x80 | $codePoint >> 12 & 0x3F)
            . chr(0x80 | $codePoint >> 6 & 0x3F) . chr(0x80 | $codePoint & 0x3F);
    }
}
