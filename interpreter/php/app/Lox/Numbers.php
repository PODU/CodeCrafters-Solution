<?php

declare(strict_types=1);

namespace Lox;

/**
 * Lox has one number type, a double, printed three different ways depending on where it shows up.
 * These match the reference implementation the CodeCrafters tests compare against.
 */
final class Numbers
{
    /** For tokens and syntax trees: six decimals, trailing zeros trimmed, always a decimal point. 42 is 42.0. */
    public static function literal(float $value): string
    {
        $trimmed = rtrim(sprintf('%.6F', $value), '0');
        return str_ends_with($trimmed, '.') ? $trimmed . '0' : $trimmed;
    }

    /** For print: the shortest round-trip digits, never in exponent form. 42 is 42. */
    public static function plain(float $value): string
    {
        $special = self::special($value);
        if ($special !== null) {
            return $special;
        }
        [$digits, $exp] = self::shortest($value);
        $sign = $value < 0 ? '-' : '';
        $length = strlen($digits);
        if ($exp < 0) {
            return $sign . '0.' . str_repeat('0', -$exp - 1) . $digits;
        }
        if ($length <= $exp + 1) {
            return $sign . $digits . str_repeat('0', $exp + 1 - $length);
        }
        return $sign . substr($digits, 0, $exp + 1) . '.' . substr($digits, $exp + 1);
    }

    /** For the result of evaluate (Go's %v): exponent form from a million up and below 0.0001, as in 1e+06. */
    public static function compact(float $value): string
    {
        $special = self::special($value);
        if ($special !== null) {
            return $special;
        }
        [$digits, $exp] = self::shortest($value);
        if ($exp >= -4 && $exp < 6) {
            return self::plain($value);
        }
        $mantissa = strlen($digits) === 1 ? $digits : $digits[0] . '.' . substr($digits, 1);
        return sprintf('%s%se%s%02d', $value < 0 ? '-' : '', $mantissa, $exp < 0 ? '-' : '+', abs($exp));
    }

    private static function special(float $value): ?string
    {
        if (is_nan($value)) {
            return 'NaN';
        }
        if (is_infinite($value)) {
            return $value > 0 ? '+Inf' : '-Inf';
        }
        if ($value == 0) {
            return fdiv(1.0, $value) < 0 ? '-0' : '0';
        }
        return null;
    }

    /**
     * The shortest digits that read back as the same double, and the decimal exponent of the first
     * digit: 1234.5 is ['12345', 3]. Tries more and more significant digits until one round-trips.
     *
     * @return array{string, int}
     */
    private static function shortest(float $value): array
    {
        $value = abs($value);
        for ($precision = 0; $precision < 17; $precision++) {
            $text = sprintf('%.' . $precision . 'e', $value);
            if ((float) $text === $value) {
                break;
            }
        }
        // PHP prints exponents without padding, like 1.5e+3 or 1.0e-7.
        preg_match('/^(\d)(?:\.(\d*))?e([+-]?\d+)$/', $text, $parts);
        $digits = rtrim($parts[1] . ($parts[2] ?? ''), '0');
        return [$digits === '' ? '0' : $digits, (int) $parts[3]];
    }
}
