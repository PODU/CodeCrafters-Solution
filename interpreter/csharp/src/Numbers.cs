using System.Globalization;
using System.Numerics;

namespace Lox;

/// <summary>
/// Lox has a single number type, a double, but prints it three different ways
/// depending on where it shows up. These match the reference implementation
/// the tests compare against.
/// </summary>
static class Numbers
{
    /// <summary>
    /// For tokens and syntax trees: like C's printf("%.6f") (correctly rounded, ties to even, from the
    /// exact binary value), trailing zeros trimmed, always a decimal point. 42 is 42.0.
    /// </summary>
    public static string Literal(double value)
    {
        if (!double.IsFinite(value))
        {
            return Special(value);
        }

        // value == mantissa * 2^exponent exactly.
        long bits = BitConverter.DoubleToInt64Bits(value);
        bool negative = bits < 0;
        int biasedExponent = (int)((bits >> 52) & 0x7FF);
        long fraction = bits & 0xF_FFFF_FFFF_FFFFL;
        BigInteger mantissa = biasedExponent == 0 ? fraction : fraction | (1L << 52);
        int exponent = biasedExponent == 0 ? -1074 : biasedExponent - 1075;

        // scaled = round(|value| * 10^6), exactly, with ties going to the even neighbour.
        BigInteger million = 1_000_000;
        BigInteger scaled;
        if (exponent >= 0)
        {
            scaled = (mantissa << exponent) * million;
        }
        else
        {
            BigInteger denominator = BigInteger.One << -exponent;
            BigInteger quotient = BigInteger.DivRem(mantissa * million, denominator, out BigInteger remainder);
            int half = (remainder * 2).CompareTo(denominator);
            if (half > 0 || (half == 0 && !quotient.IsEven))
            {
                quotient += 1;
            }
            scaled = quotient;
        }

        string digits = scaled.ToString(CultureInfo.InvariantCulture).PadLeft(7, '0');
        string integerPart = digits[..^6];
        string fractionPart = digits[^6..].TrimEnd('0');
        if (fractionPart.Length == 0)
        {
            fractionPart = "0";
        }
        string sign = negative && !scaled.IsZero ? "-" : "";
        return $"{sign}{integerPart}.{fractionPart}";
    }

    /// <summary>For print: the shortest digits that read back as the same double, never in exponent form. 42 is 42.</summary>
    public static string Plain(double value)
    {
        if (!double.IsFinite(value))
        {
            return Special(value);
        }
        if (value == 0)
        {
            return double.IsNegative(value) ? "-0" : "0";
        }

        var (digits, point) = ShortestDigits(value);
        string sign = value < 0 ? "-" : "";
        if (point <= 0)
        {
            return $"{sign}0.{new string('0', -point)}{digits}";
        }
        if (point >= digits.Length)
        {
            return sign + digits + new string('0', point - digits.Length);
        }
        return $"{sign}{digits[..point]}.{digits[point..]}";
    }

    /// <summary>
    /// For the result of the evaluate command, which the reference prints with
    /// Go's default float format: the same shortest digits, but in exponent form
    /// from a million up and below 0.0001, as in 1e+06 or 1e-05.
    /// </summary>
    public static string Compact(double value)
    {
        if (!double.IsFinite(value) || value == 0)
        {
            return Plain(value);
        }

        var (digits, point) = ShortestDigits(value);
        int exponent = point - 1; // the decimal exponent of the first digit
        if (exponent >= -4 && exponent < 6)
        {
            return Plain(value);
        }

        string mantissa = digits.Length == 1 ? digits : $"{digits[0]}.{digits[1..]}";
        string sign = value < 0 ? "-" : "";
        string exponentSign = exponent < 0 ? "-" : "+";
        string power = Math.Abs(exponent).ToString("00", CultureInfo.InvariantCulture);
        return $"{sign}{mantissa}e{exponentSign}{power}";
    }

    /// <summary>What tokenize prints in the literal column: strings bare, numbers as Literal(), and null when there's nothing.</summary>
    public static string DescribeLiteral(object? literal) => literal switch
    {
        null => "null",
        double number => Literal(number),
        _ => literal.ToString() ?? "null",
    };

    /// <summary>
    /// The shortest round-trip digits of a finite, non-zero value, without leading or trailing zeros,
    /// and where the decimal point goes: |value| == 0.DIGITS * 10^point.
    /// </summary>
    private static (string Digits, int Point) ShortestDigits(double value)
    {
        // "R" gives the shortest round-trip form on .NET Core 3.0+, e.g. "0.1", "1E+21" or "1.2345678901234568E+17".
        string text = Math.Abs(value).ToString("R", CultureInfo.InvariantCulture);
        int exponent = 0;
        int e = text.IndexOf('E');
        if (e >= 0)
        {
            exponent = int.Parse(text[(e + 1)..], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
            text = text[..e];
        }

        int dot = text.IndexOf('.');
        string digits = dot < 0 ? text : text.Remove(dot, 1);
        int point = (dot < 0 ? text.Length : dot) + exponent;

        int leadingZeros = 0;
        while (leadingZeros < digits.Length - 1 && digits[leadingZeros] == '0')
        {
            leadingZeros++;
        }
        digits = digits[leadingZeros..].TrimEnd('0');
        point -= leadingZeros;
        return (digits.Length == 0 ? "0" : digits, point);
    }

    private static string Special(double value)
    {
        if (double.IsNaN(value))
        {
            return "NaN";
        }
        return value > 0 ? "+Inf" : "-Inf";
    }
}
