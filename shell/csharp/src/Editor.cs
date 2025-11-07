using System.Diagnostics;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace CodeCrafters.Shell;

/// <summary>
/// Raw mode through stty, which works on whatever its stdin is (Console.ReadKey can't
/// cope with a redirected stdin). Only used when stdin is a terminal.
/// </summary>
public sealed class Terminal
{
    private readonly string? _original;

    public Terminal()
    {
        _original = Console.IsInputRedirected ? null : Stty("-g");
    }

    public void EnterRawMode()
    {
        // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
        if (_original is not null) Stty("-icanon", "-echo", "-isig", "min", "1", "time", "0");
    }

    public void LeaveRawMode()
    {
        if (_original is not null) Stty(_original);
    }

    private static string? Stty(params string[] args)
    {
        try
        {
            var info = new ProcessStartInfo("stty") { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
            foreach (string arg in args) info.ArgumentList.Add(arg);
            using var process = Process.Start(info);
            if (process is null) return null;
            string output = process.StandardOutput.ReadToEnd().Trim();
            process.StandardError.ReadToEnd();
            process.WaitForExit();
            return process.ExitCode == 0 ? output : null;
        }
        catch (System.ComponentModel.Win32Exception)
        {
            return null;
        }
    }
}

/// <summary>
/// replacement is the new text for line[WordStart, cursor), or null if there's nothing to
/// insert. Then Choices holds what the user could pick from (empty when nothing matched).
/// </summary>
public sealed record Completion(int WordStart, string? Replacement, List<string> Choices);

/// <summary>Works out which word the cursor is on, reading quotes and escapes along the way.</summary>
internal sealed class WordUnderCursor
{
    public List<string> Earlier { get; } = [];
    public string Text { get; }
    public int Start { get; private set; }
    public bool AfterRedirection { get; private set; }

    public WordUnderCursor(string beforeCursor)
    {
        var current = new StringBuilder();
        char quote = '\0';
        for (int i = 0; i < beforeCursor.Length; i++)
        {
            char c = beforeCursor[i];
            bool hasNext = i + 1 < beforeCursor.Length;
            if (quote == '\'')
            {
                if (c == '\'') quote = '\0';
                else current.Append(c);
            }
            else if (quote == '"')
            {
                if (c == '"') quote = '\0';
                else if (c == '\\' && hasNext && "\"\\$`".Contains(beforeCursor[i + 1])) current.Append(beforeCursor[++i]);
                else current.Append(c);
            }
            else if (c is '\'' or '"') quote = c;
            else if (c == '\\' && hasNext) current.Append(beforeCursor[++i]);
            else if (char.IsWhiteSpace(c)) FinishWord(current, i + 1);
            else if (c is '|' or '&')
            {
                FinishWord(current, i + 1);
                Earlier.Clear(); // a new command starts here
                AfterRedirection = false;
            }
            else if (c == '>')
            {
                FinishWord(current, i + 1);
                AfterRedirection = true;
            }
            else current.Append(c);
        }
        Text = current.ToString();
    }

    private void FinishWord(StringBuilder current, int nextStart)
    {
        if (current.Length > 0)
        {
            if (!AfterRedirection) Earlier.Add(current.ToString());
            AfterRedirection = false;
            current.Clear();
        }
        Start = nextStart;
    }

    public bool InCommandPosition => Earlier.Count == 0 && !AfterRedirection;
    public string CommandName => Earlier.Count > 0 ? Earlier[0] : "";
    public string Previous => Earlier.Count > 0 ? Earlier[^1] : "";
}

/// <summary>Decides what pressing TAB should do. Showing the result is the line editor's job.</summary>
public sealed class Completer(Shell shell)
{
    private const string CharsToEscape = " \t'\"\\$&|<>;()*?#`!";

    public Completion Complete(string line, int cursor)
    {
        var word = new WordUnderCursor(line[..cursor]);
        if (word.InCommandPosition && !word.Text.Contains('/'))
        {
            var names = PathSearch.StartingWith(word.Text).Concat(Builtins.Names.Where(n => n.StartsWith(word.Text, StringComparison.Ordinal)));
            return Choose(word, "", names.Distinct().ToDictionary(n => n, _ => false), escape: true);
        }
        string? script = word.AfterRedirection ? null : shell.CompletionScripts.GetValueOrDefault(word.CommandName);
        if (script is not null && !word.InCommandPosition)
        {
            var candidates = RunScript(script, word, line, cursor).Where(c => !string.IsNullOrWhiteSpace(c)).Distinct();
            // Scripts answer with exact text, so it goes in as is, with no escaping.
            return Choose(word, "", candidates.ToDictionary(c => c, _ => false), escape: false);
        }
        return CompleteFilename(word);
    }

    private Completion CompleteFilename(WordUnderCursor word)
    {
        int slash = word.Text.LastIndexOf('/');
        string directoryPart = word.Text[..(slash + 1)];
        string prefix = word.Text[(slash + 1)..];
        string? home = shell.Variable("HOME");
        string directory = directoryPart.StartsWith("~/") && home is not null
            ? Path.Join(home, directoryPart[2..])
            : shell.Resolve(directoryPart.Length == 0 ? "." : directoryPart);
        var candidates = new Dictionary<string, bool>();
        try
        {
            foreach (string entry in Directory.EnumerateFileSystemEntries(directory))
            {
                string name = Path.GetFileName(entry);
                if (name.StartsWith(prefix, StringComparison.Ordinal)) candidates[name] = Directory.Exists(entry);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // an unreadable or missing directory has nothing to offer
        }
        return Choose(word, directoryPart, candidates, escape: true);
    }

    private List<string> RunScript(string script, WordUnderCursor word, string line, int cursor)
    {
        // bash's calling convention: the command, the word being completed and the word
        // before it. For `git <TAB>` the word before it is `git` itself.
        var info = new ProcessStartInfo(script)
        {
            UseShellExecute = false,
            WorkingDirectory = shell.WorkingDirectory,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        info.ArgumentList.Add(word.CommandName);
        info.ArgumentList.Add(word.Text);
        info.ArgumentList.Add(word.Previous);
        info.Environment["COMP_LINE"] = line;
        info.Environment["COMP_POINT"] = Encoding.UTF8.GetByteCount(line[..cursor]).ToString();
        try
        {
            using var process = Process.Start(info);
            if (process is null) return [];
            process.StandardInput.Close();
            var errors = process.StandardError.ReadToEndAsync();
            string output = process.StandardOutput.ReadToEnd();
            process.WaitForExit();
            errors.Wait();
            return [.. output.Split('\n').Select(l => l.TrimEnd('\r'))];
        }
        catch (System.ComponentModel.Win32Exception)
        {
            return []; // a broken script is the same as having no suggestions
        }
    }

    /// <summary>
    /// The shared rules: one match gets completed in full, several get completed as far as
    /// they agree, and otherwise the user has a choice to make.
    /// </summary>
    private static Completion Choose(WordUnderCursor word, string directoryPart, Dictionary<string, bool> candidates, bool escape)
    {
        var names = candidates.Keys.Order(StringComparer.Ordinal).ToList();
        if (names.Count == 0) return new Completion(word.Start, null, []);
        if (names.Count == 1)
            return new Completion(word.Start, Render(directoryPart + names[0], escape) + (candidates[names[0]] ? "/" : " "), []);

        string typed = word.Text[directoryPart.Length..];
        // In sorted order the first and last differ the most, so what they share,
        // everything in between shares too.
        string first = names[0], last = names[^1];
        int common = 0;
        while (common < first.Length && common < last.Length && first[common] == last[common]) common++;
        if (common > typed.Length && first.StartsWith(typed, StringComparison.Ordinal))
            return new Completion(word.Start, Render(directoryPart + first[..common], escape), []);
        return new Completion(word.Start, null, [.. names.Select(n => candidates[n] ? n + "/" : n)]);
    }

    private static string Render(string text, bool escape) =>
        escape ? string.Concat(text.Select(c => CharsToEscape.Contains(c) ? "\\" + c : c.ToString())) : text;
}

/// <summary>A small stand-in for readline: typing, cursor keys, history and TAB completion.</summary>
public sealed class LineEditor(Shell shell, Completer completer)
{
    private const int CtrlA = 1, CtrlC = 3, CtrlD = 4, CtrlE = 5, Backspace = 8, Tab = 9;
    private const int Newline = 10, Return = 13, CtrlU = 21, Escape = 27, Delete = 127;

    private readonly Terminal _terminal = new();

    // Straight from the descriptor, a byte at a time, so nothing meant for the program
    // the user is about to run gets swallowed. Not Console.OpenStandardInput on Unix: on a
    // terminal it resets the echo and canonical flags around every read.
    private readonly Stream _input = OperatingSystem.IsWindows()
        ? Console.OpenStandardInput()
        : new FileStream(new SafeFileHandle(0, ownsHandle: false), FileAccess.Read, bufferSize: 0);
    private readonly byte[] _byte = new byte[1];
    private readonly StringBuilder _line = new();
    private string _prompt = "";
    private int _cursor;

    private void Write(string text) => shell.Stdout.Write(text);

    private static string MoveLeft(int columns) => columns == 0 ? "" : $"\u001b[{columns}D";

    private int ReadByte() => _input.Read(_byte, 0, 1) == 1 ? _byte[0] : -1;

    /// <summary>Returns the next line, or null at end of input.</summary>
    public string? ReadLine(string prompt)
    {
        // Go raw before showing the prompt, so nothing typed straight away gets echoed by
        // the terminal behind our back.
        _terminal.EnterRawMode();
        try
        {
            Write(prompt);
            return Edit(prompt);
        }
        finally
        {
            _terminal.LeaveRawMode();
        }
    }

    private string? Edit(string prompt)
    {
        _prompt = prompt;
        _line.Clear();
        _cursor = 0;
        var entries = shell.History.Entries;
        int position = entries.Count;
        string unfinished = "";
        bool previousWasTab = false;

        while (true)
        {
            int key = ReadByte();
            switch (key)
            {
                case -1:
                    return _line.Length == 0 ? null : _line.ToString();
                case Newline or Return:
                    Write("\n");
                    return _line.ToString();
                case Tab:
                    Complete(previousWasTab);
                    break;
                case Backspace or Delete:
                    DeleteBeforeCursor();
                    break;
                case Escape:
                    if (ReadByte() != '[') break;
                    switch (ReadByte())
                    {
                        case 'A' when position > 0:
                            if (position == entries.Count) unfinished = _line.ToString();
                            position--;
                            ReplaceLine(entries[position]);
                            break;
                        case 'B' when position < entries.Count:
                            position++;
                            ReplaceLine(position == entries.Count ? unfinished : entries[position]);
                            break;
                        case 'C': MoveCursorTo(Math.Min(_cursor + 1, _line.Length)); break;
                        case 'D': MoveCursorTo(Math.Max(_cursor - 1, 0)); break;
                        case 'H': MoveCursorTo(0); break;
                        case 'F': MoveCursorTo(_line.Length); break;
                        case '3':
                            ReadByte(); // the ~ that ends the Delete key's sequence
                            DeleteAtCursor();
                            break;
                    }
                    break;
                case CtrlA:
                    MoveCursorTo(0);
                    break;
                case CtrlE:
                    MoveCursorTo(_line.Length);
                    break;
                case CtrlU:
                    _line.Remove(0, _cursor);
                    _cursor = 0;
                    Redraw();
                    break;
                case CtrlC:
                    Write("^C\n" + prompt);
                    _line.Clear();
                    _cursor = 0;
                    position = entries.Count;
                    unfinished = "";
                    break;
                case CtrlD:
                    if (_line.Length == 0)
                    {
                        Write("\n");
                        return null;
                    }
                    DeleteAtCursor();
                    break;
                default:
                    if (key >= 0x20) Insert(ReadCharacter(key));
                    break;
            }
            previousWasTab = key == Tab;
        }
    }

    /// <summary>Non-ASCII characters arrive as several bytes, and the first says how many follow.</summary>
    private string ReadCharacter(int first)
    {
        int extra = first >= 0xF0 ? 3 : first >= 0xE0 ? 2 : first >= 0xC0 ? 1 : 0;
        var bytes = new List<byte> { (byte)first };
        for (int i = 0; i < extra; i++)
        {
            int next = ReadByte();
            if (next >= 0) bytes.Add((byte)next);
        }
        return Encoding.UTF8.GetString([.. bytes]);
    }

    private void Complete(bool secondTabInARow)
    {
        var completion = completer.Complete(_line.ToString(), _cursor);
        if (completion.Replacement is { } replacement)
        {
            _line.Remove(completion.WordStart, _cursor - completion.WordStart).Insert(completion.WordStart, replacement);
            _cursor = completion.WordStart + replacement.Length;
            Redraw();
        }
        else if (secondTabInARow && completion.Choices.Count > 0)
        {
            Write("\n" + string.Join("  ", completion.Choices) + "\n");
            Redraw();
        }
        else
        {
            Write("\u0007");
        }
    }

    private void Insert(string text)
    {
        _line.Insert(_cursor, text);
        _cursor += text.Length;
        string rest = _line.ToString(_cursor, _line.Length - _cursor);
        Write(text + rest + MoveLeft(rest.Length));
    }

    private void DeleteBeforeCursor()
    {
        if (_cursor == 0) return;
        _line.Remove(--_cursor, 1);
        string rest = _line.ToString(_cursor, _line.Length - _cursor);
        Write("\b" + rest + " " + MoveLeft(rest.Length + 1));
    }

    private void DeleteAtCursor()
    {
        if (_cursor == _line.Length) return;
        _line.Remove(_cursor, 1);
        string rest = _line.ToString(_cursor, _line.Length - _cursor);
        Write(rest + " " + MoveLeft(rest.Length + 1));
    }

    private void MoveCursorTo(int position)
    {
        if (position < _cursor) Write(MoveLeft(_cursor - position));
        else if (position > _cursor) Write($"\u001b[{position - _cursor}C");
        _cursor = position;
    }

    private void ReplaceLine(string text)
    {
        _line.Clear().Append(text);
        _cursor = _line.Length;
        Redraw();
    }

    private void Redraw() => Write("\r\u001b[K" + _prompt + _line + MoveLeft(_line.Length - _cursor));
}
