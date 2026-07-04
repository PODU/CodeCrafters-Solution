<?php
// Printing doubles the way the reference (Java, and Redis) does.

final class Numbers
{
    /**
     * Splits a positive finite number's shortest round-trip representation into
     * digits and a decimal exponent: value = 0.DIGITS * 10^point.
     */
    private static function decimalDigits(float $value): array
    {
        $text = sprintf('%.16e', $value);
        for ($precision = 0; $precision <= 16; $precision++) {
            $candidate = sprintf('%.' . $precision . 'e', $value);
            if ((float) $candidate === $value) {
                $text = $candidate;
                break;
            }
        }
        if (preg_match('/\A([0-9])(?:\.([0-9]+))?[eE]([+-]?[0-9]+)\z/', $text, $m) !== 1) {
            return ['0', 1];
        }
        $digits = $m[1] . ($m[2] ?? '');
        $point = (int) $m[3] + 1;
        $stripped = ltrim($digits, '0');
        $point -= strlen($digits) - strlen($stripped);
        $stripped = rtrim($stripped, '0');
        return $stripped === '' ? ['0', 1] : [$stripped, $point];
    }

    /** Plain notation from digits/point, with no exponent and no trailing zeros. */
    private static function plain(string $digits, int $point): string
    {
        if ($point <= 0) {
            return '0.' . str_repeat('0', -$point) . $digits;
        }
        if ($point >= strlen($digits)) {
            return $digits . str_repeat('0', $point - strlen($digits));
        }
        return substr($digits, 0, $point) . '.' . substr($digits, $point);
    }

    /**
     * No exponent, no trailing ".0", and just enough digits to read back the same
     * number. Geo scores like 3663832614298053 have to come out whole.
     */
    public static function formatNumber(float $value): string
    {
        if (is_nan($value)) {
            return 'nan';
        }
        if (is_infinite($value)) {
            return $value > 0 ? 'inf' : '-inf';
        }
        if ($value == floor($value) && abs($value) < 1e17) {
            return (string) (int) $value;
        }
        [$digits, $point] = self::decimalDigits(abs($value));
        return ($value < 0 ? '-' : '') . self::plain($digits, $point);
    }

    /** Adds one to a string of decimal digits. */
    private static function increment(string $digits): string
    {
        $i = strlen($digits) - 1;
        while ($i >= 0 && $digits[$i] === '9') {
            $digits[$i] = '0';
            $i--;
        }
        if ($i < 0) {
            return '1' . $digits;
        }
        $digits[$i] = chr(ord($digits[$i]) + 1);
        return $digits;
    }

    /** Java's String.format("%.Nf"): the shortest representation, rounded half-up to N decimals. */
    public static function formatFixed(float $value, int $decimals): string
    {
        if (is_nan($value)) {
            return 'NaN';
        }
        if (is_infinite($value)) {
            return $value > 0 ? 'Infinity' : '-Infinity';
        }
        $negative = $value < 0 || ($value == 0.0 && fdiv(1.0, $value) < 0);
        $abs = abs($value);
        if ($abs == 0.0) {
            [$digits, $point] = ['0', 1];
        } else {
            [$digits, $point] = self::decimalDigits($abs);
        }
        // Work with an integer string scaled by 10^decimals.
        $keep = $point + $decimals; // how many of the digits survive
        if ($keep <= 0) {
            $whole = ($keep === 0 && $digits[0] >= '5') ? '1' : '0';
        } elseif ($keep >= strlen($digits)) {
            $whole = $digits . str_repeat('0', $keep - strlen($digits));
        } else {
            $whole = substr($digits, 0, $keep);
            if ($digits[$keep] >= '5') {
                $whole = self::increment($whole);
            }
        }
        $whole = ltrim($whole, '0');
        if ($whole === '') {
            $whole = '0';
        }
        if ($decimals > 0) {
            $whole = str_pad($whole, $decimals + 1, '0', STR_PAD_LEFT);
            $whole = substr($whole, 0, strlen($whole) - $decimals) . '.' . substr($whole, -$decimals);
        }
        return ($negative ? '-' : '') . $whole;
    }
}
