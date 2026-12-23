using System.Text;

/// <summary>Commit objects are plain text: headers, a blank line, then the message.</summary>
static class Commits
{
    private const string Author = "CodeCrafters C# <csharp@codecrafters.io>";

    public static string Commit(Repository repository, string tree, IEnumerable<string> parents, string message)
    {
        var text = new StringBuilder($"tree {tree}\n");
        foreach (string parent in parents)
        {
            text.Append($"parent {parent}\n");
        }
        string when = Timestamp();
        text.Append($"author {Author} {when}\n")
            .Append($"committer {Author} {when}\n")
            .Append('\n')
            .Append(message);
        return repository.Write("commit", Encoding.UTF8.GetBytes(text.ToString()));
    }

    /// <summary>The tree a commit points to, from its first line: "tree &lt;hash&gt;".</summary>
    public static string TreeOf(Repository repository, string commitHash)
    {
        GitObject commit = repository.Read(commitHash);
        if (commit.Type != "commit")
        {
            throw new GitException($"{commitHash} is a {commit.Type}, not a commit");
        }
        string firstLine = Encoding.UTF8.GetString(commit.Content).Split('\n')[0];
        if (!firstLine.StartsWith("tree "))
        {
            throw new GitException($"commit {commitHash} has no tree");
        }
        return firstLine["tree ".Length..].Trim();
    }

    /// <summary>Seconds since the epoch and the local UTC offset, like "1700000000 +0530".</summary>
    private static string Timestamp()
    {
        DateTimeOffset now = DateTimeOffset.Now;
        TimeSpan offset = now.Offset;
        char sign = offset < TimeSpan.Zero ? '-' : '+';
        offset = offset.Duration();
        return $"{now.ToUnixTimeSeconds()} {sign}{offset.Hours:D2}{offset.Minutes:D2}";
    }
}
