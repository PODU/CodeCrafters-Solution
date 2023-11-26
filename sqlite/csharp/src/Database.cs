using System.Text;
using Microsoft.Win32.SafeHandles;

/// <summary>A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html</summary>
internal sealed class Database : IDisposable
{
    /// <summary>A row of sqlite_schema: one table, index, view or trigger.</summary>
    public sealed record SchemaEntry(string Type, string Name, string TableName, int RootPage, string? Sql);

    private static readonly byte[] Magic = Encoding.ASCII.GetBytes("SQLite format 3\0");
    private const int CacheSize = 256;

    public readonly int PageSize;
    /// <summary>The page size minus the bytes some extensions reserve at the end of each page.</summary>
    public readonly int UsableSize;
    public readonly Encoding TextEncoding;

    private readonly SafeFileHandle file;
    // Lookups by rowid keep coming back to the same few interior pages, so keep
    // the most recently used pages around. The list runs from most to least recent.
    private readonly Dictionary<int, LinkedListNode<Page>> cache = new();
    private readonly LinkedList<Page> recent = new();

    private Database(SafeFileHandle file, byte[] header)
    {
        this.file = file;
        if (!header.AsSpan(0, Magic.Length).SequenceEqual(Magic))
        {
            throw new IOException("file is not a database");
        }
        int size = new Cursor(header, 16).U16();
        PageSize = size == 1 ? 65536 : size; // 65536 doesn't fit in two bytes, so it's stored as 1
        UsableSize = PageSize - header[20];
        TextEncoding = new Cursor(header, 56).U32() switch
        {
            2 => Encoding.Unicode, // UTF-16LE
            3 => Encoding.BigEndianUnicode,
            _ => Encoding.UTF8,
        };
    }

    public static Database Open(string path)
    {
        SafeFileHandle file = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        byte[] header = new byte[100];
        if (ReadFully(file, header, 0) < header.Length)
        {
            file.Dispose();
            throw new IOException("file is not a database");
        }
        return new Database(file, header);
    }

    /// <summary>Pages are numbered from 1.</summary>
    public Page Page(int number)
    {
        if (cache.TryGetValue(number, out LinkedListNode<Page>? cached))
        {
            recent.Remove(cached);
            recent.AddFirst(cached);
            return cached.Value;
        }
        byte[] buffer = new byte[PageSize];
        long start = (long)(number - 1) * PageSize;
        if (ReadFully(file, buffer, start) < buffer.Length)
        {
            throw new IOException("page " + number + " is past the end of the file");
        }
        var page = new Page(number, buffer);
        cache[number] = recent.AddFirst(page);
        if (cache.Count > CacheSize)
        {
            cache.Remove(recent.Last!.Value.Number);
            recent.RemoveLast();
        }
        return page;
    }

    /// <summary>Keeps reading until the buffer is full or the file ends, and returns how much was read.</summary>
    private static int ReadFully(SafeFileHandle file, byte[] buffer, long offset)
    {
        int filled = 0;
        while (filled < buffer.Length)
        {
            int read = RandomAccess.Read(file, buffer.AsSpan(filled), offset + filled);
            if (read == 0)
            {
                break;
            }
            filled += read;
        }
        return filled;
    }

    /// <summary>sqlite_schema is an ordinary table whose b-tree is rooted at page 1.</summary>
    public List<SchemaEntry> Schema()
    {
        var entries = new List<SchemaEntry>();
        new BTree(this).ScanTable(1, (rowid, payload) =>
        {
            List<object?> row = Records.Decode(payload, TextEncoding);
            entries.Add(new SchemaEntry(
                (string)row[0]!, (string)row[1]!, (string)row[2]!,
                row[3] == null ? 0 : (int)(long)row[3]!,
                (string?)row[4]));
        });
        return entries;
    }

    public void Dispose()
    {
        file.Dispose();
    }
}
