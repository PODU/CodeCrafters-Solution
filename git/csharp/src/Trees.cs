using System.Text;

/// <summary>Tree objects: a directory listing of names, modes and the hashes of what they point to.</summary>
static class Trees
{
    public const string TreeMode = "40000";
    public const string BlobMode = "100644";
    public const string ExecutableMode = "100755";
    public const string SymlinkMode = "120000";
    public const string SubmoduleMode = "160000";

    public record Entry(string Mode, string Name, string Hash)
    {
        public bool IsTree => Mode == TreeMode;
    }

    /// <summary>Entries are "&lt;mode&gt; &lt;name&gt;\0&lt;20 raw hash bytes&gt;", back to back with no separators.</summary>
    public static List<Entry> Parse(byte[] content)
    {
        var entries = new List<Entry>();
        int position = 0;
        while (position < content.Length)
        {
            int space = Array.IndexOf(content, (byte)' ', position);
            int nul = space < 0 ? -1 : Array.IndexOf(content, (byte)0, space);
            if (space < 0 || nul < 0 || nul + 21 > content.Length)
            {
                throw new GitException("malformed tree object");
            }
            string mode = Encoding.ASCII.GetString(content, position, space - position);
            string name = Encoding.UTF8.GetString(content, space + 1, nul - space - 1);
            string hash = Repository.Hex(content.AsSpan(nul + 1, 20));
            entries.Add(new Entry(mode, name, hash));
            position = nul + 21;
        }
        return entries;
    }

    /// <summary>
    /// Snapshots a directory as a tree, writing blobs and subtrees as it goes.
    /// Returns null for a directory with nothing to store: Git can't record empty directories.
    /// </summary>
    public static string? WriteTree(Repository repository, string directory)
    {
        var entries = new List<Entry>();
        foreach (FileSystemInfo child in new DirectoryInfo(directory).EnumerateFileSystemInfos())
        {
            if (child.Name == ".git")
            {
                continue;
            }
            if (child.LinkTarget is string target)
            {
                entries.Add(new Entry(SymlinkMode, child.Name, repository.Write("blob", Encoding.UTF8.GetBytes(target))));
            }
            else if (child is DirectoryInfo)
            {
                if (WriteTree(repository, child.FullName) is string subtree)
                {
                    entries.Add(new Entry(TreeMode, child.Name, subtree));
                }
            }
            else
            {
                string mode = IsExecutable(child.FullName) ? ExecutableMode : BlobMode;
                entries.Add(new Entry(mode, child.Name, repository.Write("blob", File.ReadAllBytes(child.FullName))));
            }
        }
        return entries.Count == 0 ? null : repository.Write("tree", Serialize(entries));
    }

    /// <summary>
    /// Only trusts the execute bit where the file system really has one. Windows has
    /// no such bit, and git ignores it there too.
    /// </summary>
    private static bool IsExecutable(string path) =>
        !OperatingSystem.IsWindows() && (File.GetUnixFileMode(path) & UnixFileMode.UserExecute) != 0;

    private static byte[] Serialize(List<Entry> entries)
    {
        // Git sorts by name, but compares a directory as if its name ended in "/".
        // So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
        var sorted = entries
            .Select(entry => (Entry: entry, Key: Encoding.UTF8.GetBytes(entry.IsTree ? entry.Name + "/" : entry.Name)))
            .ToList();
        sorted.Sort((a, b) => new ReadOnlySpan<byte>(a.Key).SequenceCompareTo(new ReadOnlySpan<byte>(b.Key)));

        using var output = new MemoryStream();
        foreach (var (entry, _) in sorted)
        {
            output.Write(Encoding.UTF8.GetBytes($"{entry.Mode} {entry.Name}"));
            output.WriteByte(0);
            output.Write(Convert.FromHexString(entry.Hash));
        }
        return output.ToArray();
    }

    /// <summary>
    /// Recreates a tree's files under a directory, and records each one for the
    /// index. Used by clone to check out the work tree.
    /// </summary>
    public static void Checkout(Repository repository, string treeHash, string directory,
                                string prefix, List<GitIndex.Entry> checkedOut)
    {
        Directory.CreateDirectory(directory);
        foreach (Entry entry in Parse(repository.Read(treeHash).Content))
        {
            string target = Path.Combine(directory, entry.Name);
            string path = prefix + entry.Name;
            switch (entry.Mode)
            {
                case TreeMode:
                    Checkout(repository, entry.Hash, target, path + "/", checkedOut);
                    break;
                case SymlinkMode:
                {
                    byte[] link = repository.Read(entry.Hash).Content;
                    File.CreateSymbolicLink(target, Encoding.UTF8.GetString(link));
                    checkedOut.Add(new GitIndex.Entry(path, entry.Mode, entry.Hash, link.Length));
                    break;
                }
                case SubmoduleMode:
                    Directory.CreateDirectory(target); // a submodule: just leave an empty directory
                    checkedOut.Add(new GitIndex.Entry(path, entry.Mode, entry.Hash, 0));
                    break;
                default:
                {
                    byte[] content = repository.Read(entry.Hash).Content;
                    File.WriteAllBytes(target, content);
                    if (entry.Mode == ExecutableMode && !OperatingSystem.IsWindows())
                    {
                        var mode = File.GetUnixFileMode(target);
                        File.SetUnixFileMode(target,
                            mode | UnixFileMode.UserExecute | UnixFileMode.GroupExecute | UnixFileMode.OtherExecute);
                    }
                    checkedOut.Add(new GitIndex.Entry(path, entry.Mode, entry.Hash, content.Length));
                    break;
                }
            }
        }
    }
}
