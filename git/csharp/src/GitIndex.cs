using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

/// <summary>
/// Writes .git/index, the staging area, after a checkout. Without it, real git
/// thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
/// </summary>
static class GitIndex
{
    public record Entry(string Path, string Mode, string Hash, long Size);

    public static void Write(Repository repository, List<Entry> entries)
    {
        var sorted = entries
            .Select(entry => (Entry: entry, Name: Encoding.UTF8.GetBytes(entry.Path)))
            .ToList();
        sorted.Sort((a, b) => new ReadOnlySpan<byte>(a.Name).SequenceCompareTo(new ReadOnlySpan<byte>(b.Name)));

        using var output = new MemoryStream();
        output.Write("DIRC"u8);
        WriteInt32(output, 2);
        WriteInt32(output, sorted.Count);

        foreach (var (entry, name) in sorted)
        {
            // ctime, mtime, device, inode, owner and group are left at zero. Git sees
            // the stat data doesn't match, checks the contents instead, and fills it in.
            var head = new byte[62];
            BinaryPrimitives.WriteInt32BigEndian(head.AsSpan(24), Convert.ToInt32(entry.Mode, 8));
            BinaryPrimitives.WriteInt32BigEndian(head.AsSpan(36), (int)entry.Size);
            Convert.FromHexString(entry.Hash).CopyTo(head, 40);
            BinaryPrimitives.WriteInt16BigEndian(head.AsSpan(60), (short)Math.Min(name.Length, 0xFFF));
            output.Write(head);
            output.Write(name);
            // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
            int padding = 8 - ((62 + name.Length) % 8);
            output.Write(new byte[padding]);
        }

        byte[] body = output.ToArray();
        output.Write(SHA1.HashData(body)); // the file ends with a checksum of everything before it
        File.WriteAllBytes(System.IO.Path.Combine(repository.GitDirectory, "index"), output.ToArray());
    }

    private static void WriteInt32(Stream output, int value)
    {
        Span<byte> buffer = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(buffer, value);
        output.Write(buffer);
    }
}
