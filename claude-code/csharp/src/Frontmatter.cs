using System.Globalization;
using System.Text;

/// <summary>
/// Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
/// flat map of strings, which is all skill metadata needs. It understands:
///   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
///   key: |                   key: >                       plain values that wrap
///     literal lines            folded lines                 onto indented lines
/// Nested maps and lists are kept as their raw text.
/// </summary>
internal sealed record Frontmatter(IReadOnlyDictionary<string, string> Fields, string Body)
{
    public static Frontmatter Parse(string text)
    {
        string normalized = text.Replace("\r\n", "\n");
        if (normalized.StartsWith('﻿'))
        {
            normalized = normalized[1..];
        }
        List<string> lines = Lines(normalized);
        if (lines.Count == 0 || Strip(lines[0]) != "---")
        {
            return new Frontmatter(new Dictionary<string, string>(), Strip(normalized)); // no frontmatter: it's all body
        }
        int end = -1;
        for (int i = 1; i < lines.Count; i++)
        {
            if (Strip(lines[i]) == "---")
            {
                end = i;
                break;
            }
        }
        if (end < 0)
        {
            return new Frontmatter(new Dictionary<string, string>(), Strip(normalized));
        }
        string body = Strip(string.Join("\n", lines.Skip(end + 1)));
        return new Frontmatter(ParseYaml(lines.GetRange(1, end - 1)), body);
    }

    private static Dictionary<string, string> ParseYaml(List<string> lines)
    {
        var fields = new Dictionary<string, string>();
        int i = 0;
        while (i < lines.Count)
        {
            string line = lines[i];
            if (IsBlank(line) || StripLeading(line).StartsWith('#') || IsWhitespace(line[0]))
            {
                i++; // blank, a comment, or stray indentation that belongs to nothing
                continue;
            }
            int colon = line.IndexOf(':');
            if (colon <= 0)
            {
                i++;
                continue;
            }
            string key = Strip(line[..colon]);
            string value = Strip(line[(colon + 1)..]);
            i++;

            // Gather the indented lines that continue this key.
            int start = i;
            while (i < lines.Count && (IsBlank(lines[i]) || IsWhitespace(lines[i][0])))
            {
                i++;
            }
            List<string> continuation = lines.GetRange(start, i - start);

            if (value.StartsWith('|') || value.StartsWith('>'))
            {
                fields[key] = BlockScalar(value.StartsWith('|'), continuation);
            }
            else if (value.StartsWith('"'))
            {
                fields[key] = DoubleQuoted(JoinFolded(value, continuation));
            }
            else if (value.StartsWith('\''))
            {
                fields[key] = SingleQuoted(JoinFolded(value, continuation));
            }
            else
            {
                fields[key] = StripComment(JoinFolded(value, continuation));
            }
        }
        return fields;
    }

    /// <summary>Plain and quoted values can wrap; the line breaks fold into single spaces.</summary>
    private static string JoinFolded(string first, List<string> continuation)
    {
        var value = new StringBuilder(first);
        foreach (string line in continuation)
        {
            if (!IsBlank(line))
            {
                value.Append(value.Length == 0 ? "" : " ").Append(Strip(line));
            }
        }
        return value.ToString();
    }

    /// <summary>"|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed.</summary>
    private static string BlockScalar(bool literal, List<string> lines)
    {
        int indent = int.MaxValue;
        foreach (string line in lines)
        {
            if (!IsBlank(line))
            {
                indent = Math.Min(indent, line.Length - StripLeading(line).Length);
            }
        }
        var value = new StringBuilder();
        foreach (string line in lines)
        {
            string content = IsBlank(line) ? "" : line[indent..];
            if (value.Length > 0)
            {
                value.Append(literal || content.Length == 0 ? "\n" : " ");
            }
            value.Append(content);
        }
        return Strip(value.ToString());
    }

    private static string DoubleQuoted(string raw)
    {
        var value = new StringBuilder();
        for (int i = 1; i < raw.Length; i++)
        {
            char c = raw[i];
            if (c == '"')
            {
                break;
            }
            if (c == '\\' && i + 1 < raw.Length)
            {
                char escaped = raw[++i];
                value.Append(escaped switch
                {
                    'n' => '\n',
                    't' => '\t',
                    '0' => '\0',
                    _ => escaped, // \" \\ \/ and anything else stand for themselves
                });
            }
            else
            {
                value.Append(c);
            }
        }
        return value.ToString();
    }

    private static string SingleQuoted(string raw)
    {
        var value = new StringBuilder();
        for (int i = 1; i < raw.Length; i++)
        {
            char c = raw[i];
            if (c == '\'')
            {
                if (i + 1 < raw.Length && raw[i + 1] == '\'')
                {
                    value.Append('\''); // '' is an escaped quote
                    i++;
                    continue;
                }
                break;
            }
            value.Append(c);
        }
        return value.ToString();
    }

    /// <summary>In a plain value, " #" starts a comment.</summary>
    private static string StripComment(string value)
    {
        int hash = value.IndexOf(" #", StringComparison.Ordinal);
        return Strip(hash >= 0 ? value[..hash] : value);
    }

    // The skill parsing is defined in terms of Java's whitespace rules, so these mirror them.

    /// <summary>Java's Character.isWhitespace: Unicode spaces except the non-breaking ones, plus \t-\r and \x1C-\x1F.</summary>
    public static bool IsWhitespace(char c)
    {
        UnicodeCategory category = char.GetUnicodeCategory(c);
        bool separator = category is UnicodeCategory.SpaceSeparator or UnicodeCategory.LineSeparator
            or UnicodeCategory.ParagraphSeparator;
        return (separator && c is not (' ' or ' ' or ' '))
            || (c >= '\t' && c <= '\r')
            || (c >= '\u001C' && c <= '\u001F');
    }

    /// <summary>Java's String.strip().</summary>
    public static string Strip(string text)
    {
        int start = 0;
        int end = text.Length;
        while (start < end && IsWhitespace(text[start]))
        {
            start++;
        }
        while (end > start && IsWhitespace(text[end - 1]))
        {
            end--;
        }
        return text[start..end];
    }

    /// <summary>Java's String.stripLeading().</summary>
    public static string StripLeading(string text)
    {
        int start = 0;
        while (start < text.Length && IsWhitespace(text[start]))
        {
            start++;
        }
        return text[start..];
    }

    /// <summary>Java's String.isBlank().</summary>
    public static bool IsBlank(string text) => text.All(IsWhitespace);

    /// <summary>Java's String.lines(): split at \n, \r or \r\n, with no empty line after a final break.</summary>
    private static List<string> Lines(string text)
    {
        var lines = new List<string>();
        int start = 0;
        for (int i = 0; i < text.Length; i++)
        {
            char c = text[i];
            if (c != '\n' && c != '\r')
            {
                continue;
            }
            lines.Add(text[start..i]);
            if (c == '\r' && i + 1 < text.Length && text[i + 1] == '\n')
            {
                i++;
            }
            start = i + 1;
        }
        if (start < text.Length)
        {
            lines.Add(text[start..]);
        }
        return lines;
    }
}
