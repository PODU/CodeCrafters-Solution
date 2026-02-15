using System.Text;

namespace codecrafters_grep;

public enum ColorMode { Always, Never, Auto }

public sealed class Options
{
    public bool OnlyMatching { get; set; }
    public bool Recursive { get; set; }
    public ColorMode Color { get; set; } = ColorMode.Never;
}

/// <summary>Runs a compiled pattern over stdin or files and prints what grep would.</summary>
public sealed class Grep
{
    private const string HighlightStart = "\u001b[01;31m";
    private const string HighlightEnd = "\u001b[m";

    private readonly Pattern _pattern;
    private readonly Options _options;
    private readonly bool _highlight;
    private readonly StreamWriter _out = new(Console.OpenStandardOutput(), new UTF8Encoding(false), 1 << 16)
    {
        AutoFlush = false,
    };

    private bool _anyLineMatched;
    private bool _anyErrors;

    public Grep(Pattern pattern, Options options)
    {
        _pattern = pattern;
        _options = options;
        _highlight = options.Color switch
        {
            ColorMode.Always => true,
            ColorMode.Auto => !Console.IsOutputRedirected,
            _ => false,
        };
    }

    /// <summary>Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong.</summary>
    public int Run(List<string> files)
    {
        if (files.Count == 0 && _options.Recursive)
        {
            SearchTree(".", fromCurrentDirectory: true);
        }
        else if (files.Count == 0)
        {
            try
            {
                using var input = Console.OpenStandardInput();
                using var buffer = new MemoryStream();
                input.CopyTo(buffer);
                Search(Encoding.UTF8.GetString(buffer.ToArray()), null);
            }
            catch (IOException e)
            {
                Error($"(standard input): {e.Message}");
            }
        }
        else
        {
            var showNames = files.Count > 1;
            foreach (var file in files)
            {
                if (Directory.Exists(file))
                {
                    if (_options.Recursive)
                    {
                        SearchTree(file, fromCurrentDirectory: false);
                    }
                    else
                    {
                        Error($"{file}: Is a directory");
                    }
                }
                else
                {
                    SearchFile(file, file, showNames);
                }
            }
        }

        _out.Flush();
        if (_anyErrors)
        {
            return 2;
        }
        return _anyLineMatched ? 0 : 1;
    }

    /// <summary>With -r, every match gets its file's path in front, even if only one file turns up.</summary>
    private void SearchTree(string root, bool fromCurrentDirectory)
    {
        // Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
        // A trailing slash on the directory is dropped, so dir/ gives dir/fruits.txt.
        var name = root;
        while (name.Length > 1 && name.EndsWith('/'))
        {
            name = name[..^1];
        }
        Walk(root, fromCurrentDirectory ? "" : name + "/", name);
    }

    /// <summary>Depth first, in name order, building names with "/" so they look the same everywhere.</summary>
    private void Walk(string directory, string prefix, string display)
    {
        string[] entries;
        try
        {
            entries = Directory.GetFileSystemEntries(directory);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Error($"{display}: {e.Message}");
            return;
        }
        Array.Sort(entries, StringComparer.Ordinal);
        foreach (var entry in entries)
        {
            var name = prefix + Path.GetFileName(entry);
            if (Directory.Exists(entry))
            {
                Walk(entry, name + "/", name);
            }
            else if (File.Exists(entry))
            {
                SearchFile(entry, name, true);
            }
        }
    }

    private void SearchFile(string path, string name, bool showName)
    {
        try
        {
            Search(Encoding.UTF8.GetString(File.ReadAllBytes(path)), showName ? name : null);
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            Error($"{name}: No such file or directory");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Error($"{name}: {e.Message}");
        }
    }

    private void Search(string content, string? fileName)
    {
        var prefix = fileName == null ? "" : fileName + ":";
        foreach (var line in SplitLines(content))
        {
            var text = Pattern.ToCodePoints(line);
            if (_pattern.Find(text, 0) == null)
            {
                continue;
            }
            _anyLineMatched = true;

            // grep ends lines with \n everywhere, so no WriteLine and its platform line separator.
            if (_options.OnlyMatching)
            {
                foreach (var match in MatchesIn(text))
                {
                    _out.Write(prefix + Paint(text, match.Start, match.End) + "\n");
                }
            }
            else if (_highlight)
            {
                _out.Write(prefix + HighlightMatches(text) + "\n");
            }
            else
            {
                _out.Write(prefix + line + "\n");
            }
        }
    }

    /// <summary>
    /// Every non-overlapping match in the line, left to right. Empty matches are
    /// skipped over, since there's nothing in them to print or colour.
    /// </summary>
    private List<Match> MatchesIn(int[] text)
    {
        var matches = new List<Match>();
        var from = 0;
        while (from <= text.Length)
        {
            if (_pattern.Find(text, from) is not { } match)
            {
                break;
            }
            if (match.End == match.Start)
            {
                from = match.Start + 1;
            }
            else
            {
                matches.Add(match);
                from = match.End;
            }
        }
        return matches;
    }

    private string HighlightMatches(int[] text)
    {
        var result = new StringBuilder();
        var written = 0;
        foreach (var match in MatchesIn(text))
        {
            result.Append(Slice(text, written, match.Start)).Append(Paint(text, match.Start, match.End));
            written = match.End;
        }
        return result.Append(Slice(text, written, text.Length)).ToString();
    }

    private string Paint(int[] text, int start, int end)
    {
        var piece = Slice(text, start, end);
        return _highlight ? HighlightStart + piece + HighlightEnd : piece;
    }

    private static string Slice(int[] text, int start, int end)
    {
        var result = new StringBuilder();
        for (var i = start; i < end; i++)
        {
            result.Append(char.ConvertFromUtf32(text[i]));
        }
        return result.ToString();
    }

    /// <summary>Lines split on \n. A newline at the very end finishes the last line rather than starting a new one.</summary>
    private static string[] SplitLines(string content)
    {
        // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
        if (content.Length == 0)
        {
            return [""];
        }
        if (content.EndsWith('\n'))
        {
            content = content[..^1];
        }
        return content.Split('\n');
    }

    private void Error(string message)
    {
        _out.Flush();
        Console.Error.Write($"grep: {message}\n");
        _anyErrors = true;
    }
}
