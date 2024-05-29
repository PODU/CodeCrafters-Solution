using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;

namespace CodecraftersRedis;

/// <summary>Plain string keys, plus the commands that work on any key.</summary>
public sealed class StringCommands
{
    private readonly Database _db;

    public StringCommands(Database db)
    {
        _db = db;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["SET"] = Set;
        handlers["GET"] = (_, args) => Resp.Bulk(_db.Get<string>(args[1]));
        handlers["DEL"] = Del;
        handlers["INCR"] = Incr;
        handlers["TYPE"] = (_, args) => Resp.Simple(_db.TypeOf(args[1]));
        handlers["KEYS"] = Keys;
    }

    private byte[] Set(Client client, List<string> args)
    {
        string key = args[1];
        string value = args[2];
        long? deadline = null;
        for (int i = 3; i < args.Count; i++)
        {
            switch (args[i].ToUpperInvariant())
            {
                case "EX":
                    deadline = Database.Now() + long.Parse(args[++i]) * 1000;
                    break;
                case "PX":
                    deadline = Database.Now() + long.Parse(args[++i]);
                    break;
                default:
                    throw new CommandError("ERR syntax error");
            }
        }
        _db.Put(key, value);
        _db.ExpireAt(key, deadline);
        return Resp.Ok;
    }

    private byte[] Del(Client client, List<string> args)
    {
        if (args.Count < 2)
        {
            throw new WrongArity();
        }
        return Resp.Integer(args.Skip(1).Count(key => _db.Remove(key)));
    }

    private byte[] Incr(Client client, List<string> args)
    {
        string key = args[1];
        string? current = _db.Get<string>(key);
        long value;
        try
        {
            value = checked((current == null ? 0 : long.Parse(current)) + 1);
        }
        catch (Exception e) when (e is FormatException or OverflowException)
        {
            throw new CommandError("ERR value is not an integer or out of range");
        }
        _db.Put(key, value.ToString());
        return Resp.Integer(value);
    }

    private byte[] Keys(Client client, List<string> args)
    {
        var pattern = GlobToRegex(args[1]);
        return Resp.BulkArray(_db.Keys().Where(key => pattern.IsMatch(key)));
    }

    /// <summary>Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape.</summary>
    public static Regex GlobToRegex(string glob)
    {
        var regex = new StringBuilder("^");
        for (int i = 0; i < glob.Length; i++)
        {
            char c = glob[i];
            switch (c)
            {
                case '*':
                    regex.Append(".*");
                    break;
                case '?':
                    regex.Append('.');
                    break;
                case '[':
                    int close = glob.IndexOf(']', i + 1);
                    if (close < 0)
                    {
                        regex.Append("\\[");
                    }
                    else
                    {
                        string set = glob.Substring(i + 1, close - i - 1).Replace("\\", "\\\\");
                        regex.Append('[').Append(set.StartsWith('^') ? "\\" + set : set).Append(']');
                        i = close;
                    }
                    break;
                case '\\':
                    if (i + 1 < glob.Length)
                    {
                        regex.Append(Regex.Escape(glob[++i].ToString()));
                    }
                    break;
                default:
                    regex.Append(Regex.Escape(c.ToString()));
                    break;
            }
        }
        // \z rather than $, which would also match just before a trailing newline.
        regex.Append("\\z");
        return new Regex(regex.ToString(), RegexOptions.Singleline | RegexOptions.CultureInvariant);
    }
}

/// <summary>
/// Bitmaps aren't a type of their own. They're ordinary strings read and written
/// one bit at a time, and bit 0 is the highest bit of the first byte.
/// </summary>
public sealed class BitmapCommands
{
    // Real Redis stops at 512MB strings, which is 2^32 bits.
    private const long MaxOffset = (1L << 32) - 1;

    private readonly Database _db;

    public BitmapCommands(Database db)
    {
        _db = db;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["SETBIT"] = SetBit;
        handlers["GETBIT"] = GetBit;
        handlers["STRLEN"] = (_, args) => Resp.Integer(BytesOf(args[1]).Length);
        handlers["BITCOUNT"] = BitCount;
        handlers["BITOP"] = BitOp;
    }

    private byte[] SetBit(Client client, List<string> args)
    {
        string key = args[1];
        long offset = ParseOffset(args[2]);
        string bit = args[3];
        if (bit != "0" && bit != "1")
        {
            throw new CommandError("ERR bit is not an integer or out of range");
        }

        byte[] bytes = BytesOf(key);
        int index = (int)(offset >> 3);
        if (index >= bytes.Length)
        {
            System.Array.Resize(ref bytes, index + 1); // new bytes come in as zeros
        }
        int mask = 0x80 >> (int)(offset & 7);
        int previous = (bytes[index] & mask) != 0 ? 1 : 0;
        bytes[index] = bit == "1" ? (byte)(bytes[index] | mask) : (byte)(bytes[index] & ~mask);
        _db.Put(key, Resp.Text(bytes));
        return Resp.Integer(previous);
    }

    private byte[] GetBit(Client client, List<string> args)
    {
        byte[] bytes = BytesOf(args[1]);
        long offset = ParseOffset(args[2]);
        if ((offset >> 3) >= bytes.Length)
        {
            return Resp.Integer(0);
        }
        return Resp.Integer((bytes[(int)(offset >> 3)] & (0x80 >> (int)(offset & 7))) != 0 ? 1 : 0);
    }

    private byte[] BitCount(Client client, List<string> args)
    {
        byte[] bytes = BytesOf(args[1]);
        int start = 0;
        int end = bytes.Length - 1;
        if (args.Count >= 4)
        {
            // Byte positions, inclusive, and negative ones count back from the end.
            start = Clamp(long.Parse(args[2]), bytes.Length);
            end = Math.Min(Clamp(long.Parse(args[3]), bytes.Length), bytes.Length - 1);
        }
        long count = 0;
        for (int i = start; i <= end; i++)
        {
            count += BitOperations.PopCount((uint)bytes[i]);
        }
        return Resp.Integer(count);
    }

    private byte[] BitOp(Client client, List<string> args)
    {
        string operation = args[1].ToUpperInvariant();
        string destination = args[2];
        var sources = args.Skip(3).ToList();
        if (sources.Count == 0)
        {
            throw new WrongArity();
        }
        if (operation == "NOT" && sources.Count != 1)
        {
            throw new CommandError("ERR BITOP NOT must be called with a single source key.");
        }
        if (operation is not ("AND" or "OR" or "XOR" or "NOT"))
        {
            throw new CommandError("ERR syntax error");
        }

        var inputs = sources.Select(BytesOf).ToList();
        int length = inputs.Max(input => input.Length);
        var result = new byte[length];
        for (int i = 0; i < length; i++)
        {
            // Shorter inputs act as if they were padded out with zero bytes.
            int combined = ByteAt(inputs[0], i);
            foreach (var input in inputs.Skip(1))
            {
                int b = ByteAt(input, i);
                combined = operation switch
                {
                    "AND" => combined & b,
                    "OR" => combined | b,
                    _ => combined ^ b,
                };
            }
            result[i] = (byte)(operation == "NOT" ? ~combined : combined);
        }

        if (length == 0)
        {
            _db.Remove(destination);
        }
        else
        {
            _db.Put(destination, Resp.Text(result));
            _db.ExpireAt(destination, null);
        }
        return Resp.Integer(length);
    }

    private byte[] BytesOf(string key)
    {
        string? value = _db.Get<string>(key);
        return value == null ? System.Array.Empty<byte>() : Resp.Bytes(value);
    }

    private static int ByteAt(byte[] bytes, int index) => index < bytes.Length ? bytes[index] : 0;

    private static int Clamp(long index, int length)
    {
        if (index < 0)
        {
            index += length;
        }
        return (int)Math.Max(0, Math.Min(index, int.MaxValue));
    }

    private static long ParseOffset(string text)
    {
        if (long.TryParse(text, out long offset) && offset >= 0 && offset <= MaxOffset)
        {
            return offset;
        }
        throw new CommandError("ERR bit offset is not an integer or out of range");
    }
}
