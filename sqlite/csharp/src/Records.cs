using System.Text;

/// <summary>
/// The record format, which is how SQLite stores a row: a header listing each
/// column's "serial type", then the column values back to back.
/// https://www.sqlite.org/fileformat.html#record_format
///
/// Values come back as null, long, double, string or byte[].
/// </summary>
internal static class Records
{
    public static List<object?> Decode(byte[] payload, Encoding textEncoding)
    {
        var header = new Cursor(payload, 0);
        int headerSize = (int)header.Varint(); // this count includes the varint itself
        var serialTypes = new List<long>();
        while (header.Position < headerSize)
        {
            serialTypes.Add(header.Varint());
        }

        var body = new Cursor(payload, headerSize);
        var values = new List<object?>(serialTypes.Count);
        foreach (long serialType in serialTypes)
        {
            values.Add(ReadValue(body, serialType, textEncoding));
        }
        return values;
    }

    private static object? ReadValue(Cursor body, long serialType, Encoding textEncoding)
    {
        switch ((int)Math.Min(serialType, 12))
        {
            case 0: return null;
            case 1: return body.Signed(1);
            case 2: return body.Signed(2);
            case 3: return body.Signed(3);
            case 4: return body.Signed(4);
            case 5: return body.Signed(6);
            case 6: return body.Signed(8);
            case 7: return BitConverter.Int64BitsToDouble(body.Signed(8));
            case 8: return 0L; // the constants 0 and 1 take no space in the body at all
            case 9: return 1L;
            case 10:
            case 11:
                throw new InvalidOperationException("reserved serial type " + serialType);
            default:
                // From 12 up: even numbers are blobs, odd numbers are text.
                if (serialType % 2 == 0)
                {
                    return body.Take((int)((serialType - 12) / 2));
                }
                return textEncoding.GetString(body.Take((int)((serialType - 13) / 2)));
        }
    }
}
