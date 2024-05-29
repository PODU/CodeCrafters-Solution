using System.Buffers.Binary;

namespace CodecraftersRedis;

/// <summary>
/// Reads RDB snapshots. Only string values are supported, which covers the
/// challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
/// </summary>
public sealed class Rdb
{
    private const int Metadata = 0xFA;
    private const int ResizeDb = 0xFB;
    private const int ExpireMillis = 0xFC;
    private const int ExpireSeconds = 0xFD;
    private const int SelectDb = 0xFE;
    private const int End = 0xFF;
    private const int StringValue = 0x00;

    private readonly byte[] _data;
    private int _position;

    private Rdb(byte[] data)
    {
        _data = data;
    }

    /// <summary>A missing file just means we start out empty.</summary>
    public static void Load(string file, Database db)
    {
        if (File.Exists(file))
        {
            Load(File.ReadAllBytes(file), db);
        }
    }

    public static void Load(byte[] data, Database db) => new Rdb(data).ReadInto(db);

    private void ReadInto(Database db)
    {
        if (!Resp.Text(Take(9)).StartsWith("REDIS", StringComparison.Ordinal))
        {
            throw new IOException("not an RDB file");
        }

        long? expiresAt = null;
        while (_position < _data.Length)
        {
            int opcode = Take(1)[0];
            switch (opcode)
            {
                case Metadata:
                    ReadString(); // name
                    ReadString(); // value
                    break;
                case SelectDb:
                    ReadLength();
                    break;
                case ResizeDb:
                    ReadLength(); // how many keys
                    ReadLength(); // how many of them expire
                    break;
                case ExpireSeconds:
                    expiresAt = BinaryPrimitives.ReadUInt32LittleEndian(Take(4)) * 1000L;
                    break;
                case ExpireMillis:
                    expiresAt = BinaryPrimitives.ReadInt64LittleEndian(Take(8));
                    break;
                case End:
                    return; // a checksum follows, which we don't bother checking
                case StringValue:
                    string key = ReadString();
                    string value = ReadString();
                    if (expiresAt == null || expiresAt > Database.Now())
                    {
                        db.Put(key, value);
                        db.ExpireAt(key, expiresAt);
                    }
                    expiresAt = null;
                    break;
                default:
                    throw new IOException($"unsupported RDB value type {opcode}");
            }
        }
    }

    private byte[] Take(int count)
    {
        if (_position + count > _data.Length)
        {
            throw new EndOfStreamException("RDB file ends early");
        }
        var bytes = _data.AsSpan(_position, count).ToArray();
        _position += count;
        return bytes;
    }

    /// <summary>
    /// The top two bits of the first byte say how the length is stored: 6 bits,
    /// 14 bits, or a full 4 bytes. 0b11 means it's one of the special string
    /// encodings instead, which ReadString deals with.
    /// </summary>
    private int ReadLength()
    {
        int first = Take(1)[0];
        return (first >> 6) switch
        {
            0 => first & 0x3F,
            1 => ((first & 0x3F) << 8) | Take(1)[0],
            2 => BinaryPrimitives.ReadInt32BigEndian(Take(4)),
            _ => throw new IOException($"expected a length but found encoding {first & 0x3F}"),
        };
    }

    private string ReadString()
    {
        if (_position >= _data.Length)
        {
            throw new EndOfStreamException("RDB file ends early");
        }
        int first = _data[_position];
        if (first >> 6 == 3)
        {
            _position++;
            // Small numbers are stored as little-endian integers rather than text.
            return (first & 0x3F) switch
            {
                0 => ((sbyte)Take(1)[0]).ToString(),
                1 => BinaryPrimitives.ReadInt16LittleEndian(Take(2)).ToString(),
                2 => BinaryPrimitives.ReadInt32LittleEndian(Take(4)).ToString(),
                _ => throw new IOException("LZF-compressed strings aren't supported"),
            };
        }
        return Resp.Text(Take(ReadLength()));
    }
}

/// <summary>
/// The append-only file: every write, in the same format clients send it, so it
/// can be replayed after a restart. A manifest next to it says which file is the
/// one currently being written to.
/// </summary>
public sealed class Aof
{
    private readonly FileStream _file;
    private readonly bool _syncEveryWrite;

    private Aof(FileStream file, bool syncEveryWrite)
    {
        _file = file;
        _syncEveryWrite = syncEveryWrite;
    }

    /// <summary>Sets up the directory, manifest and file if they're missing, and replays whatever is already there.</summary>
    public static Aof Open(Config config, Action<List<string>> replay)
    {
        string directory = Path.Combine(config.Get("dir")!, config.Get("appenddirname")!);
        string baseName = config.Get("appendfilename")!;
        string manifest = Path.Combine(directory, baseName + ".manifest");

        string fileName;
        if (File.Exists(manifest))
        {
            fileName = IncrementalFileIn(manifest, baseName);
        }
        else
        {
            Directory.CreateDirectory(directory);
            fileName = baseName + ".1.incr.aof";
            File.WriteAllBytes(Path.Combine(directory, fileName), System.Array.Empty<byte>());
            File.WriteAllText(manifest, $"file {fileName} seq 1 type i\n");
        }

        string path = Path.Combine(directory, fileName);
        if (File.Exists(path))
        {
            ReplayFrom(path, replay);
        }
        var stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read);
        return new Aof(stream, string.Equals(config.Get("appendfsync"), "always", StringComparison.OrdinalIgnoreCase));
    }

    public void Append(List<string> command)
    {
        byte[] bytes = Resp.BulkArray(command);
        _file.Write(bytes, 0, bytes.Length);
        // "always" means it must be on disk before the client hears back.
        _file.Flush(_syncEveryWrite);
    }

    /// <summary>Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i</summary>
    private static string IncrementalFileIn(string manifest, string baseName)
    {
        string? found = null;
        foreach (string line in File.ReadAllLines(manifest))
        {
            string[] words = line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            string? name = null;
            string? type = null;
            for (int i = 0; i + 1 < words.Length; i += 2)
            {
                if (words[i] == "file")
                {
                    name = words[i + 1];
                }
                else if (words[i] == "type")
                {
                    type = words[i + 1];
                }
            }
            if (type == "i" && name != null)
            {
                found = name; // if there are several, the last one is the newest
            }
        }
        return found ?? baseName + ".1.incr.aof";
    }

    private static void ReplayFrom(string path, Action<List<string>> replay)
    {
        using var input = File.OpenRead(path);
        var reader = new RespReader(input);
        try
        {
            List<string>? command;
            while ((command = reader.ReadCommand()) != null)
            {
                if (command.Count > 0)
                {
                    replay(command);
                }
            }
        }
        catch (EndOfStreamException)
        {
            // A crash can leave half a command at the end. Everything before it still counts.
        }
    }
}
