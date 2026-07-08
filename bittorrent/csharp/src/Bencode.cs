using System.Collections;
using System.Globalization;
using System.Text;

/// <summary>
/// Bencode, the format torrent files and trackers use. Decoded values are:
///   strings      -> byte[] (they're often binary, like piece hashes)
///   integers     -> long
///   lists        -> List&lt;object&gt;
///   dictionaries -> SortedDictionary&lt;string, object&gt;, keys in Latin-1 so every byte survives
///
/// Dictionaries are sorted (ordinally, which for Latin-1 is byte order), so
/// re-encoding gives back the exact bytes. The info hash depends on that.
/// </summary>
internal sealed class Bencode
{
    private readonly byte[] _data;
    private int _position;

    private Bencode(byte[] data, int position)
    {
        _data = data;
        _position = position;
    }

    public static object Decode(byte[] data)
    {
        var decoder = new Bencode(data, 0);
        object value = decoder.Next();
        if (decoder._position != data.Length)
        {
            throw new ArgumentException("trailing data after bencoded value at byte " + decoder._position);
        }
        return value;
    }

    /// <summary>Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it.</summary>
    public static object DecodePrefix(byte[] data, out int end)
    {
        var decoder = new Bencode(data, 0);
        object value = decoder.Next();
        end = decoder._position;
        return value;
    }

    public static SortedDictionary<string, object> NewDictionary() => new(StringComparer.Ordinal);

    private byte Peek()
    {
        if (_position >= _data.Length)
        {
            throw new ArgumentException("unexpected end of bencoded data");
        }
        return _data[_position];
    }

    private object Next()
    {
        byte type = Peek();
        if (type == 'i')
        {
            _position++;
            return long.Parse(ReadUntil('e'), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
        }
        if (type == 'l')
        {
            _position++;
            var list = new List<object>();
            while (Peek() != 'e')
            {
                list.Add(Next());
            }
            _position++;
            return list;
        }
        if (type == 'd')
        {
            _position++;
            var dictionary = NewDictionary();
            while (Peek() != 'e')
            {
                if (Next() is not byte[] keyBytes)
                {
                    throw new ArgumentException("dictionary key isn't a string at position " + _position);
                }
                dictionary[Encoding.Latin1.GetString(keyBytes)] = Next();
            }
            _position++;
            return dictionary;
        }
        if (type >= '0' && type <= '9')
        {
            int length = int.Parse(ReadUntil(':'), NumberStyles.None, CultureInfo.InvariantCulture);
            if (_position + length > _data.Length)
            {
                throw new ArgumentException("string runs past the end of the data");
            }
            byte[] text = _data.AsSpan(_position, length).ToArray();
            _position += length;
            return text;
        }
        throw new ArgumentException("unexpected byte '" + (char)type + "' at position " + _position);
    }

    private string ReadUntil(char terminator)
    {
        int start = _position;
        while (Peek() != terminator)
        {
            _position++;
        }
        return Encoding.ASCII.GetString(_data, start, _position++ - start);
    }

    public static byte[] Encode(object value)
    {
        var output = new MemoryStream();
        Write(value, output);
        return output.ToArray();
    }

    private static void Write(object value, MemoryStream output)
    {
        switch (value)
        {
            case byte[] bytes:
                output.Write(Encoding.ASCII.GetBytes(bytes.Length + ":"));
                output.Write(bytes);
                break;
            case string text:
                Write(Encoding.Latin1.GetBytes(text), output);
                break;
            case long number:
                output.Write(Encoding.ASCII.GetBytes("i" + number.ToString(CultureInfo.InvariantCulture) + "e"));
                break;
            case int number:
                Write((long)number, output);
                break;
            case IDictionary map:
                output.WriteByte((byte)'d');
                // Bencode wants keys in byte order. Ordinal order of Latin-1 strings already is.
                var sorted = NewDictionary();
                foreach (DictionaryEntry entry in map)
                {
                    sorted[(string)entry.Key] = entry.Value!;
                }
                foreach (var (key, item) in sorted)
                {
                    Write(key, output);
                    Write(item, output);
                }
                output.WriteByte((byte)'e');
                break;
            case IList list:
                output.WriteByte((byte)'l');
                foreach (object item in list)
                {
                    Write(item, output);
                }
                output.WriteByte((byte)'e');
                break;
            default:
                throw new ArgumentException("can't bencode a " + value.GetType().Name);
        }
    }
}
