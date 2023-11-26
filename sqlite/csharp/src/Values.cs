using System.Globalization;
using System.Text;

/// <summary>Comparing and printing column values (null, long, double, string or byte[]).</summary>
internal static class Values
{
    /// <summary>
    /// SQLite's sort order: NULL, then numbers, then text, then blobs. Text
    /// compares byte by byte as UTF-8, after what the collation does to it.
    /// </summary>
    public static int Compare(object? a, object? b, string collation = "BINARY")
    {
        int classA = SortClass(a);
        int classB = SortClass(b);
        if (classA != classB)
        {
            return classA.CompareTo(classB);
        }
        return a switch
        {
            null => 0,
            long x when b is long y => x.CompareTo(y),
            long or double => ToDouble(a).CompareTo(ToDouble(b!)),
            string x => Collate(x, collation).AsSpan().SequenceCompareTo(Collate((string)b!, collation)),
            byte[] x => x.AsSpan().SequenceCompareTo((byte[])b!),
            _ => throw new ArgumentException("can't compare " + a),
        };
    }

    /// <summary>The collations SQLite has built in. Others would need the code that defined them.</summary>
    public static bool IsKnownCollation(string collation)
    {
        return collation is "BINARY" or "NOCASE" or "RTRIM";
    }

    /// <summary>
    /// Text as the bytes a collation compares: NOCASE folds only ASCII A-Z to
    /// lower case, RTRIM drops trailing spaces, BINARY leaves it alone.
    /// </summary>
    private static byte[] Collate(string text, string collation)
    {
        if (collation == "RTRIM")
        {
            text = text.TrimEnd(' ');
        }
        byte[] bytes = Encoding.UTF8.GetBytes(text);
        if (collation == "NOCASE")
        {
            for (int i = 0; i < bytes.Length; i++)
            {
                if (bytes[i] is >= (byte)'A' and <= (byte)'Z')
                {
                    bytes[i] += 'a' - 'A';
                }
            }
        }
        return bytes;
    }

    private static int SortClass(object? value)
    {
        return value switch
        {
            null => 0,
            long or double => 1,
            string => 2,
            _ => 3,
        };
    }

    private static double ToDouble(object number)
    {
        return number is long whole ? whole : (double)number;
    }

    /// <summary>
    /// Converts a value the way SQLite does before comparing it, given the
    /// affinity the comparison applies to it: INTEGER, REAL and NUMERIC turn
    /// text that looks like a number into that number, TEXT turns numbers into
    /// text, and anything else (BLOB, or null for none) changes nothing.
    /// https://www.sqlite.org/datatype3.html#type_conversions_prior_to_comparison
    /// </summary>
    public static object? ApplyAffinity(object? value, string? affinity)
    {
        return affinity switch
        {
            "INTEGER" or "REAL" or "NUMERIC" when value is string text => AsNumber(text) ?? text,
            "TEXT" when value is long or double => Format(value),
            _ => value,
        };
    }

    private static object? AsNumber(string text)
    {
        string trimmed = text.Trim();
        if (trimmed.Length == 0 || trimmed.Any(c => !char.IsAsciiDigit(c) && "+-.eE".IndexOf(c) < 0))
        {
            return null; // keeps out words .NET would read as numbers, like "Infinity"
        }
        if (long.TryParse(trimmed, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out long whole))
        {
            return whole;
        }
        if (double.TryParse(trimmed, NumberStyles.Float, CultureInfo.InvariantCulture, out double real))
        {
            return real;
        }
        return null;
    }

    /// <summary>Formats a value the way the sqlite3 shell prints it: NULL as nothing at all.</summary>
    public static string Format(object? value)
    {
        return value switch
        {
            null => "",
            double d => FormatReal(d),
            byte[] blob => Encoding.UTF8.GetString(blob),
            long l => l.ToString(CultureInfo.InvariantCulture),
            _ => value.ToString() ?? "",
        };
    }

    private static string FormatReal(double d)
    {
        if (double.IsInfinity(d))
        {
            return d > 0 ? "Inf" : "-Inf";
        }
        // Whole numbers keep a ".0", as in SQLite.
        if (d == Math.Floor(d) && Math.Abs(d) < 1e15)
        {
            return ((long)d).ToString(CultureInfo.InvariantCulture) + ".0";
        }
        if (double.IsNaN(d))
        {
            return "NaN";
        }
        return (d < 0 ? "-" : "") + SqliteDecimal(Math.Abs(d));
    }

    /// <summary>
    /// What SQLite's printf("%!.15g") gives: 15 significant digits without
    /// trailing zeros, plain unless the exponent is below -4 or 15 and up, then
    /// like "1.5e-07". The ! makes sure there's always a digit after the point.
    /// </summary>
    private static string SqliteDecimal(double d)
    {
        // "E20" gives 21 significant digits, like "1.50000000000000000000E-007". SQLite
        // rounds those to 15 with halves going up, where .NET's "E14" would round them to even.
        string text = d.ToString("E20", CultureInfo.InvariantCulture);
        int e = text.IndexOf('E');
        char[] all = text[..e].Replace(".", "").ToCharArray();
        int power = int.Parse(text[(e + 1)..], CultureInfo.InvariantCulture);
        bool carry = all[15] >= '5';
        for (int i = 14; carry && i >= 0; i--)
        {
            carry = all[i] == '9';
            all[i] = carry ? '0' : (char)(all[i] + 1);
        }
        string digits = (carry ? "1" : "") + new string(all, 0, carry ? 14 : 15);
        power += carry ? 1 : 0;
        digits = digits.TrimEnd('0');
        if (digits.Length == 0)
        {
            digits = "0";
        }

        if (power < -4 || power >= 15)
        {
            string fraction = digits.Length > 1 ? digits[1..] : "0";
            return digits[..1] + "." + fraction + "e" + (power < 0 ? "-" : "+") + Math.Abs(power).ToString("00", CultureInfo.InvariantCulture);
        }
        if (power < 0)
        {
            return "0." + new string('0', -power - 1) + digits;
        }
        string whole = digits.Length > power + 1 ? digits[..(power + 1)] : digits.PadRight(power + 1, '0');
        string rest = digits.Length > power + 1 ? digits[(power + 1)..] : "0";
        return whole + "." + rest;
    }
}
