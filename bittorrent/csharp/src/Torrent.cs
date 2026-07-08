using System.Security.Cryptography;
using System.Text;

/// <summary>What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link.</summary>
internal sealed record Torrent(string TrackerUrl, byte[] InfoHash, long Length, int PieceLength, List<byte[]> PieceHashes)
{
    public static Torrent FromFile(string path)
    {
        if (Bencode.Decode(File.ReadAllBytes(path)) is not IDictionary<string, object> metainfo)
        {
            throw new FormatException("torrent should be a dictionary");
        }
        string announce = Encoding.UTF8.GetString(Field<byte[]>(metainfo, "announce", "a string"));
        var info = Field<IDictionary<string, object>>(metainfo, "info", "a dictionary");
        // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
        return FromInfo(announce, info, Sha1(Bencode.Encode(info)));
    }

    /// <summary>For magnet links, where the info dictionary arrives from a peer instead of a file.</summary>
    public static Torrent FromInfo(string trackerUrl, IDictionary<string, object> info, byte[] infoHash)
    {
        if (!info.ContainsKey("length") && info.ContainsKey("files"))
        {
            throw new ArgumentException("multi-file torrents aren't supported");
        }
        byte[] pieces = Field<byte[]>(info, "pieces", "a string");
        var hashes = new List<byte[]>();
        for (int i = 0; i + 20 <= pieces.Length; i += 20)
        {
            hashes.Add(pieces.AsSpan(i, 20).ToArray());
        }
        long length = Field<long>(info, "length", "an integer");
        int pieceLength = (int)Field<long>(info, "piece length", "an integer");
        return new Torrent(trackerUrl, infoHash, length, pieceLength, hashes);
    }

    /// <summary>A required field of the given type. Bad torrents get an error naming the field, not a cast exception.</summary>
    private static T Field<T>(IDictionary<string, object> dictionary, string key, string description)
    {
        if (!dictionary.TryGetValue(key, out object? value))
        {
            throw new FormatException($"torrent is missing '{key}'");
        }
        return value is T typed ? typed : throw new FormatException($"torrent's '{key}' should be {description}");
    }

    /// <summary>Every piece is PieceLength long except the last, which gets whatever is left over.</summary>
    public int SizeOfPiece(int index)
    {
        long start = (long)index * PieceLength;
        return (int)Math.Min(PieceLength, Length - start);
    }

    public string Describe()
    {
        var text = new StringBuilder()
            .Append("Tracker URL: ").Append(TrackerUrl).Append('\n')
            .Append("Length: ").Append(Length).Append('\n')
            .Append("Info Hash: ").Append(Hex(InfoHash)).Append('\n')
            .Append("Piece Length: ").Append(PieceLength).Append('\n')
            .Append("Piece Hashes:");
        foreach (byte[] hash in PieceHashes)
        {
            text.Append('\n').Append(Hex(hash));
        }
        return text.ToString();
    }

    public static IDictionary<string, object> Dictionary(object value) => (IDictionary<string, object>)value;

    public static byte[] Sha1(byte[] data) => SHA1.HashData(data);

    public static string Hex(byte[] bytes) => Convert.ToHexStringLower(bytes);
}
