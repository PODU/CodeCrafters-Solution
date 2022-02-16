<?php

declare(strict_types=1);

/** A blob. Text and blobs are both byte strings in PHP, so blobs get wrapped to tell them apart. */
final class Blob
{
    public function __construct(public readonly string $bytes)
    {
    }
}

/** Comparing, parsing and printing column values (null, int, float, string or Blob). */
final class Values
{
    private function __construct()
    {
    }

    /**
     * SQLite's sort order: NULL, then numbers, then text, then blobs. Text
     * compares byte by byte as UTF-8, which is the default BINARY collation.
     */
    public static function compare(mixed $a, mixed $b): int
    {
        $classA = self::sortClass($a);
        $classB = self::sortClass($b);
        if ($classA !== $classB) {
            return $classA <=> $classB;
        }
        return match (true) {
            $a === null => 0,
            is_int($a) && is_int($b) => $a <=> $b,
            is_int($a), is_float($a) => (float) $a <=> (float) $b,
            // strcmp, not <=>, which would compare "10" and "9" as numbers.
            is_string($a) => self::sign(strcmp($a, $b)),
            $a instanceof Blob => self::sign(strcmp($a->bytes, $b->bytes)),
            default => throw new InvalidArgumentException('can\'t compare ' . get_debug_type($a)),
        };
    }

    private static function sortClass(mixed $value): int
    {
        return match (true) {
            $value === null => 0,
            is_int($value), is_float($value) => 1,
            is_string($value) => 2,
            default => 3,
        };
    }

    private static function sign(int $comparison): int
    {
        return $comparison <=> 0;
    }

    /**
     * Converts the operands of a comparison the way SQLite does, going by the
     * affinity of each side. A column gets its affinity from its declared type,
     * and a literal has none.
     * https://www.sqlite.org/datatype3.html#type_conversions_prior_to_comparison
     *
     * @return array{mixed, mixed}
     */
    public static function applyComparisonAffinity(mixed $a, Affinity $affinityA, mixed $b, Affinity $affinityB): array
    {
        if ($affinityA->isNumeric() && !$affinityB->isNumeric()) {
            return [$a, self::toNumeric($b)];
        }
        if ($affinityB->isNumeric() && !$affinityA->isNumeric()) {
            return [self::toNumeric($a), $b];
        }
        if ($affinityA === Affinity::Text && $affinityB === Affinity::None) {
            return [$a, self::toText($b)];
        }
        if ($affinityB === Affinity::Text && $affinityA === Affinity::None) {
            return [self::toText($a), $b];
        }
        return [$a, $b];
    }

    /** Converts a value the way storing it in a column with this affinity would. */
    public static function applyAffinity(mixed $value, Affinity $affinity): mixed
    {
        return match (true) {
            $affinity->isNumeric() => self::toNumeric($value),
            $affinity === Affinity::Text => self::toText($value),
            default => $value,
        };
    }

    /** NUMERIC affinity: text that is a well-formed number becomes that number. */
    private static function toNumeric(mixed $value): mixed
    {
        if (!is_string($value)
                || preg_match('/^\s*[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?\s*$/', $value) !== 1) {
            return $value;
        }
        $text = trim($value);
        $int = self::parseInt($text);
        if ($int !== null) {
            return $int;
        }
        $float = (float) $text;
        // A real with no fractional part that fits in an integer becomes one.
        return $float === floor($float) && abs($float) < 9.2e18 ? (int) $float : $float;
    }

    /** TEXT affinity: numbers become text, written the way SQLite writes them. */
    private static function toText(mixed $value): mixed
    {
        return is_int($value) || is_float($value) ? self::format($value) : $value;
    }

    /** Like Java's Long.parseLong: digits with an optional sign, in range, or null. */
    public static function parseInt(string $text): ?int
    {
        if (preg_match('/^([+-]?)0*(\d+)$/', $text, $match) !== 1) {
            return null;
        }
        [, $sign, $digits] = $match;
        $limit = $sign === '-' ? '9223372036854775808' : '9223372036854775807';
        if (strlen($digits) > 19 || (strlen($digits) === 19 && strcmp($digits, $limit) > 0)) {
            return null;
        }
        return $sign === '-' && $digits === '9223372036854775808' ? PHP_INT_MIN : (int) ($sign . $digits);
    }

    /**
     * Like Java's Double.parseDouble: a decimal number, maybe with an exponent
     * and an f or d suffix, or NaN or Infinity. Whitespace around it is ignored.
     */
    public static function parseFloat(string $text): ?float
    {
        $text = trim($text);
        if (preg_match('/^([+-]?)(?:(NaN)|(Infinity)|((?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)[fFdD]?)$/', $text, $match) !== 1) {
            return null;
        }
        $value = match (true) {
            ($match[2] ?? '') !== '' => NAN,
            ($match[3] ?? '') !== '' => INF,
            default => (float) $match[4],
        };
        return $match[1] === '-' ? -$value : $value;
    }

    /** Formats a value the way the sqlite3 shell prints it: NULL as nothing at all. */
    public static function format(mixed $value): string
    {
        return match (true) {
            $value === null => '',
            is_float($value) => self::formatReal($value),
            $value instanceof Blob => $value->bytes,
            default => (string) $value,
        };
    }

    /**
     * Like SQLite's "%!.15g": 15 significant digits with trailing zeros
     * dropped, but always at least one digit after the point. Exponents
     * below -4 or from 15 up are written like 1.0e+20 or 1.5e-05.
     */
    private static function formatReal(float $d): string
    {
        if (is_infinite($d)) {
            return $d > 0 ? 'Inf' : '-Inf';
        }
        if (is_nan($d)) {
            return ''; // SQLite stores NaN as NULL
        }
        // sprintf does the rounding to 15 digits, which can carry into the exponent.
        preg_match('/^(-?)(\d)\.(\d+)e([+-]\d+)$/', sprintf('%.14e', $d), $match);
        [, $sign, $first, $rest, $exponent] = $match;
        $digits = $first . $rest;
        $exponent = (int) $exponent;

        if ($exponent < -4 || $exponent >= 15) {
            $fraction = rtrim($rest, '0');
            return sprintf('%s%s.%se%s%02d', $sign, $first, $fraction === '' ? '0' : $fraction,
                $exponent < 0 ? '-' : '+', abs($exponent));
        }
        if ($exponent >= 0) {
            $whole = substr($digits, 0, $exponent + 1);
            $fraction = substr($digits, $exponent + 1);
        } else {
            $whole = '0';
            $fraction = str_repeat('0', -$exponent - 1) . $digits;
        }
        $fraction = rtrim($fraction, '0');
        return $sign . $whole . '.' . ($fraction === '' ? '0' : $fraction);
    }
}
