using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;

/// <summary>Thrown for anything git itself would call fatal. Main prints it and exits 128.</summary>
sealed class GitException(string message) : Exception(message);

record GitObject(string Type, byte[] Content);

/// <summary>
/// The .git directory, and the object database inside it. Every object is stored
/// as its own zlib-compressed file, named after the SHA-1 of "&lt;type&gt; &lt;size&gt;\0&lt;content&gt;".
/// </summary>
sealed class Repository(string workTree)
{
    public string WorkTree { get; } = Path.GetFullPath(workTree);
    public string GitDirectory => Path.Combine(WorkTree, ".git");

    public void Init(string branch)
    {
        Directory.CreateDirectory(Path.Combine(GitDirectory, "objects"));
        Directory.CreateDirectory(Path.Combine(GitDirectory, "refs", "heads"));
        Directory.CreateDirectory(Path.Combine(GitDirectory, "refs", "tags"));
        File.WriteAllText(Path.Combine(GitDirectory, "HEAD"), $"ref: refs/heads/{branch}\n");
    }

    /// <summary>Stores an object, if it isn't already there, and returns its hash in hex.</summary>
    public string Write(string type, byte[] content)
    {
        byte[] stored = WithHeader(type, content);
        string hash = Hex(SHA1.HashData(stored));
        string file = ObjectPath(hash);
        if (!File.Exists(file))
        {
            string directory = Path.GetDirectoryName(file)!;
            Directory.CreateDirectory(directory);
            // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
            string temporary = Path.Combine(directory, $"tmp_obj_{Guid.NewGuid():N}");
            File.WriteAllBytes(temporary, Deflate(stored));
            File.Move(temporary, file, overwrite: true);
        }
        return hash;
    }

    /// <summary>The hash an object would get, without storing it.</summary>
    public static string Hash(string type, byte[] content) => Hex(SHA1.HashData(WithHeader(type, content)));

    public GitObject Read(string hash)
    {
        string file = hash.Length >= 4 ? ObjectPath(hash) : "";
        if (!File.Exists(file))
        {
            throw new GitException($"Not a valid object name {hash}");
        }
        byte[] stored = Inflate(File.ReadAllBytes(file));
        int space = Array.IndexOf(stored, (byte)' ');
        int nul = space < 0 ? -1 : Array.IndexOf(stored, (byte)0, space);
        if (space < 0 || nul < 0)
        {
            throw new GitException($"object {hash} is corrupt");
        }
        string type = Encoding.ASCII.GetString(stored, 0, space);
        return new GitObject(type, stored[(nul + 1)..]);
    }

    /// <summary>
    /// Turns an object name the user typed into a full hash. Like git, a unique prefix of at
    /// least four hex digits will do. A full hash is taken as is, whether it exists or not.
    /// </summary>
    public string Resolve(string name, string notFound = "Not a valid object name")
    {
        string prefix = name.ToLowerInvariant();
        if (prefix.Length < 4 || prefix.Length > 40 || !prefix.All(char.IsAsciiHexDigitLower))
        {
            throw new GitException($"{notFound} {name}");
        }
        if (prefix.Length == 40)
        {
            return prefix;
        }
        string directory = Path.Combine(GitDirectory, "objects", prefix[..2]);
        string[] matches = Directory.Exists(directory)
            ? Directory.GetFiles(directory, prefix[2..] + "*")
                .Select(file => prefix[..2] + Path.GetFileName(file))
                .Where(hash => hash.Length == 40 && hash.All(char.IsAsciiHexDigitLower))
                .Order(StringComparer.Ordinal)
                .ToArray()
            : [];
        if (matches.Length > 1)
        {
            // git lists the candidates before giving up, so the user can pick a longer prefix.
            Console.Error.WriteLine($"error: short object ID {name} is ambiguous");
            Console.Error.WriteLine("hint: The candidates are:");
            foreach (string hash in matches)
            {
                Console.Error.WriteLine($"hint:   {hash[..7]} {Read(hash).Type}");
            }
        }
        return matches.Length == 1 ? matches[0] : throw new GitException($"{notFound} {name}");
    }

    /// <summary>Like Read, but null instead of an error when the object isn't there.</summary>
    public GitObject? TryRead(string hash) => File.Exists(ObjectPath(hash)) ? Read(hash) : null;

    public void WriteRef(string name, string hash)
    {
        string path = Path.Combine(GitDirectory, name);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, hash + "\n");
    }

    // The first two hex digits become a directory, so no one directory ends up with millions of files.
    private string ObjectPath(string hash) => Path.Combine(GitDirectory, "objects", hash[..2], hash[2..]);

    private static byte[] WithHeader(string type, byte[] content)
    {
        byte[] header = Encoding.ASCII.GetBytes($"{type} {content.Length}\0");
        return [.. header, .. content];
    }

    public static string Hex(ReadOnlySpan<byte> bytes) => Convert.ToHexStringLower(bytes);

    private static byte[] Deflate(byte[] data)
    {
        using var output = new MemoryStream();
        using (var zlib = new ZLibStream(output, CompressionLevel.Optimal, leaveOpen: true))
        {
            zlib.Write(data);
        }
        return output.ToArray();
    }

    private static byte[] Inflate(byte[] data)
    {
        try
        {
            using var zlib = new ZLibStream(new MemoryStream(data), CompressionMode.Decompress);
            using var output = new MemoryStream();
            zlib.CopyTo(output);
            return output.ToArray();
        }
        catch (InvalidDataException)
        {
            throw new GitException("object file is corrupt");
        }
    }
}
