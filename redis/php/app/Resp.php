<?php
// The Redis wire format: building replies, and parsing commands out of the
// bytes a connection has received so far. PHP strings are byte strings, so any
// bytes a client sends come back out exactly as they went in.

final class Resp
{
    public const OK = "+OK\r\n";
    public const NULL_BULK = "\$-1\r\n";
    public const NULL_ARRAY = "*-1\r\n";
    public const EMPTY_ARRAY = "*0\r\n";

    public static function simple(string $text): string
    {
        return '+' . $text . "\r\n";
    }

    public static function error(string $message): string
    {
        return '-' . $message . "\r\n";
    }

    public static function integer(int $value): string
    {
        return ':' . $value . "\r\n";
    }

    public static function bulk(?string $text): string
    {
        return $text === null ? self::NULL_BULK : '$' . strlen($text) . "\r\n" . $text . "\r\n";
    }

    /** $items are already-encoded replies. */
    public static function arrayOf(array $items): string
    {
        return '*' . count($items) . "\r\n" . implode('', $items);
    }

    /** An array of bulk strings. That's also exactly how a command looks on the wire. */
    public static function bulkArray(array $items): string
    {
        $out = '*' . count($items) . "\r\n";
        foreach ($items as $item) {
            $item = (string) $item;
            $out .= '$' . strlen($item) . "\r\n" . $item . "\r\n";
        }
        return $out;
    }

    public static function isError(?string $reply): bool
    {
        return $reply !== null && $reply !== '' && $reply[0] === '-';
    }
}

final class RespParser
{
    /** The line starting at $pos (without its line ending) and where the next one starts, or null if incomplete. */
    public static function line(string $buf, int $pos): ?array
    {
        if ($pos > strlen($buf)) {
            return null;
        }
        $nl = strpos($buf, "\n", $pos);
        if ($nl === false) {
            return null;
        }
        $end = $nl;
        if ($end > $pos && $buf[$end - 1] === "\r") {
            $end--;
        }
        return [substr($buf, $pos, $end - $pos), $nl + 1];
    }

    /** Lengths and counts, like Java's Integer.parseInt. */
    private static function length(string $text): int
    {
        if (preg_match('/\A[+-]?[0-9]{1,10}\z/', $text) !== 1) {
            throw new ProtocolError("invalid length '{$text}'");
        }
        $n = (int) $text;
        if ($n < -2147483648 || $n > 2147483647) {
            throw new ProtocolError("invalid length {$n}");
        }
        return $n;
    }

    /**
     * The next command starting at $buf[$pos], as [args, end] where end is where
     * the following one starts. Null when it hasn't fully arrived yet. args can be
     * empty (a blank line or "*0"), which callers just skip.
     */
    public static function parse(string $buf, int $pos): ?array
    {
        $len = strlen($buf);
        if ($pos >= $len) {
            return null;
        }
        if ($buf[$pos] !== '*') {
            // An "inline" command, which is what you get from typing into telnet or nc.
            $nl = strpos($buf, "\n", $pos);
            if ($nl === false) {
                return null;
            }
            $line = trim(substr($buf, $pos, $nl - $pos), "\x00..\x20");
            $words = $line === '' ? [] : preg_split('/[ \t\n\x0B\f\r]+/', $line, -1, PREG_SPLIT_NO_EMPTY);
            return [$words === false ? [] : $words, $nl + 1];
        }

        $header = self::line($buf, $pos + 1);
        if ($header === null) {
            return null;
        }
        $count = self::length($header[0]);
        $at = $header[1];
        $args = [];
        for ($i = 0; $i < $count; $i++) {
            if ($at >= $len) {
                return null;
            }
            if ($buf[$at] !== '$') {
                throw new ProtocolError("expected '\$' but got " . ord($buf[$at]));
            }
            $lengthLine = self::line($buf, $at + 1);
            if ($lengthLine === null) {
                return null;
            }
            $n = self::length($lengthLine[0]);
            if ($n < 0) {
                throw new ProtocolError("negative bulk length {$n}");
            }
            $start = $lengthLine[1];
            if ($start + $n + 2 > $len) {
                return null;
            }
            $args[] = substr($buf, $start, $n);
            $at = $start + $n + 2; // skip the \r\n after the value
        }
        return [$args, $at];
    }
}
