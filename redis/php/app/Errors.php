<?php
// Errors a command can throw, which Commands::execute turns into error replies,
// plus the argument and number parsing helpers that throw them.

/** The message goes back to the client as it is. */
class CommandError extends RuntimeException
{
    public static function wrongType(): self
    {
        return new self('WRONGTYPE Operation against a key holding the wrong kind of value');
    }
}

/** Becomes "ERR wrong number of arguments for '<name>' command". */
class WrongArgs extends RuntimeException
{
}

/** Becomes "ERR value is not an integer or out of range". */
class NotInteger extends RuntimeException
{
}

/** Garbage on the wire: the connection gets dropped. */
class ProtocolError extends RuntimeException
{
}

final class Args
{
    /** $args[$i], or WrongArgs if the client didn't send that many. */
    public static function get(array $args, int $i): string
    {
        if ($i < 0 || $i >= count($args)) {
            throw new WrongArgs();
        }
        return (string) $args[$i];
    }

    /** Everything from index $from on; WrongArgs if even $from is past the end. */
    public static function from(array $args, int $from): array
    {
        if ($from > count($args)) {
            throw new WrongArgs();
        }
        return array_slice($args, $from);
    }

    /** A signed 64-bit integer, with the same rules as Java's Long.parseLong. */
    public static function parseLong(string $text): int
    {
        if (preg_match('/\A([+-]?)0*([0-9]+)\z/', $text, $m) !== 1) {
            throw new NotInteger();
        }
        $negative = $m[1] === '-';
        $digits = $m[2];
        $limit = $negative ? '9223372036854775808' : '9223372036854775807';
        if (strlen($digits) > 19 || (strlen($digits) === 19 && strcmp($digits, $limit) > 0)) {
            throw new NotInteger();
        }
        if ($negative) {
            return $digits === '9223372036854775808' ? PHP_INT_MIN : -((int) $digits);
        }
        return (int) $digits;
    }

    /** A signed 32-bit integer, like Java's Integer.parseInt. */
    public static function parseInt(string $text): int
    {
        $value = self::parseLong($text);
        if ($value < -2147483648 || $value > 2147483647) {
            throw new NotInteger();
        }
        return $value;
    }

    /** Like Java's Double.parseDouble (surrounding whitespace allowed, NaN and Infinity spelled out). Null when invalid. */
    public static function parseDouble(string $text): ?float
    {
        $trimmed = trim($text, "\x00..\x20");
        $pattern = '/\A([+-]?)(NaN|Infinity|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)[fFdD]?\z/';
        if (preg_match($pattern, $trimmed, $m) !== 1) {
            return null;
        }
        if ($m[2] === 'NaN') {
            return NAN;
        }
        if ($m[2] === 'Infinity') {
            return $m[1] === '-' ? -INF : INF;
        }
        return (float) ($m[1] . $m[2]);
    }
}
