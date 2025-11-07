using System.Text;

namespace CodeCrafters.Shell;

/// <summary>Fd is 1 for stdout and 2 for stderr.</summary>
public sealed record Redirection(int Fd, string Target, bool Append);

public sealed record Command(List<string> Argv, List<Redirection> Redirections);

/// <summary>A whole input line: one command, or several joined by pipes, maybe ending in &amp;.</summary>
public sealed record ParsedLine(List<Command> Commands, bool Background);

public sealed class ShellSyntaxException(string token) : Exception($"syntax error near unexpected token `{token}'");

/// <summary>
/// Turns a line into commands, handling quotes, escapes, $VAR expansion and the |, &amp; and &gt;
/// operators in a single pass. Expansion has to happen here because whether a value gets
/// split into words depends on the quotes around it.
/// </summary>
public sealed class Parser
{
    private readonly string _input;
    private readonly Func<string, string?> _lookup;
    private int _pos;
    private readonly StringBuilder _word = new();
    private bool _inWord;
    private bool _plain = true; // the current word has no quotes, escapes or expansions
    private readonly List<Command> _commands = [];
    private List<string> _argv = [];
    private List<Redirection> _redirections = [];
    private bool _hasContent;
    private bool _expectingTarget;
    private int _targetFd = 1;
    private bool _targetAppend;
    private bool _background;

    private Parser(string input, Func<string, string?> lookup)
    {
        _input = input;
        _lookup = lookup;
    }

    public static ParsedLine Parse(string line, Func<string, string?> lookup) => new Parser(line, lookup).Run();

    private static bool IsNameChar(char c) => c == '_' || char.IsAsciiLetterOrDigit(c);

    public static bool IsValidName(string name) =>
        name.Length > 0 && (name[0] == '_' || char.IsAsciiLetter(name[0])) && name.All(IsNameChar);

    private char At(int index) => index < _input.Length ? _input[index] : '\0';

    private ParsedLine Run()
    {
        while (_pos < _input.Length)
        {
            char c = _input[_pos];
            switch (c)
            {
                case '\'': SingleQuoted(); break;
                case '"': DoubleQuoted(); break;
                case '\\': Escape(); break;
                case '$': Expansion(quoted: false); break;
                case '|': Pipe(); break;
                case '&': Ampersand(); break;
                case '>': Redirect(); break;
                case '~': Tilde(); break;
                default:
                    if (char.IsWhiteSpace(c))
                    {
                        EndWord();
                    }
                    else
                    {
                        StartWord();
                        _word.Append(c);
                    }
                    _pos++;
                    break;
            }
        }

        EndWord();
        if (_expectingTarget) throw new ShellSyntaxException("newline");
        if (_hasContent) EndCommand();
        else if (_commands.Count > 0) throw new ShellSyntaxException("newline"); // the line ended right after a |
        return new ParsedLine(_commands, _background);
    }

    private void SingleQuoted()
    {
        StartQuotedWord();
        int close = _input.IndexOf('\'', _pos + 1);
        int end = close < 0 ? _input.Length : close;
        _word.Append(_input, _pos + 1, end - _pos - 1);
        _pos = end + 1;
    }

    private void DoubleQuoted()
    {
        StartQuotedWord();
        _pos++;
        while (_pos < _input.Length && _input[_pos] != '"')
        {
            char c = _input[_pos];
            if (c == '\\' && _pos + 1 < _input.Length && "\"\\$`\n".Contains(_input[_pos + 1]))
            {
                _word.Append(_input[_pos + 1]);
                _pos += 2;
            }
            else if (c == '$')
            {
                Expansion(quoted: true);
            }
            else
            {
                _word.Append(c);
                _pos++;
            }
        }
        _pos++;
    }

    private void Escape()
    {
        StartQuotedWord();
        if (_pos + 1 < _input.Length) _word.Append(_input[_pos + 1]);
        _pos += 2;
    }

    /// <summary>Handles $NAME and ${NAME}. Anything else starting with $ is just a dollar sign.</summary>
    private void Expansion(bool quoted)
    {
        int nameStart, nameEnd, next;
        if (At(_pos + 1) == '{')
        {
            nameStart = _pos + 2;
            nameEnd = _input.IndexOf('}', nameStart);
            next = nameEnd + 1;
        }
        else
        {
            nameStart = nameEnd = _pos + 1;
            while (nameEnd < _input.Length && IsNameChar(_input[nameEnd])) nameEnd++;
            next = nameEnd;
        }

        if (nameEnd < 0 || !IsValidName(_input[nameStart..nameEnd]))
        {
            if (!quoted) StartWord();
            _word.Append('$');
            _pos++;
            return;
        }

        string? value = _lookup(_input[nameStart..nameEnd]);
        _pos = next;
        _plain = false;
        _hasContent = true;
        if (value is null) return; // an unset name adds nothing, not even an empty word
        if (quoted)
        {
            _word.Append(value);
            return;
        }
        // Unquoted values get split on whitespace, so `$a` with a="x y" passes two args.
        foreach (char c in value)
        {
            if (char.IsWhiteSpace(c))
            {
                EndWord();
            }
            else
            {
                StartWord();
                _word.Append(c);
            }
        }
        _plain = false;
    }

    private void Pipe()
    {
        EndWord();
        if (_expectingTarget || !_hasContent) throw new ShellSyntaxException("|");
        EndCommand();
        _pos++;
    }

    private void Ampersand()
    {
        EndWord();
        // There's no && or mid-line &, so the only legal place is the very end.
        if (_expectingTarget || !_hasContent || !string.IsNullOrWhiteSpace(_input[(_pos + 1)..]))
            throw new ShellSyntaxException("&");
        _background = true;
        _pos = _input.Length;
    }

    private void Redirect()
    {
        int fd = 1;
        // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
        string word = _word.ToString();
        if (_inWord && _plain && (word == "1" || word == "2"))
        {
            fd = word[0] - '0';
            _word.Clear();
            _inWord = false;
        }
        EndWord();
        if (_expectingTarget) throw new ShellSyntaxException(">");
        bool append = At(_pos + 1) == '>';
        _pos += append ? 2 : 1;
        _expectingTarget = true;
        _targetFd = fd;
        _targetAppend = append;
        _hasContent = true;
    }

    private void Tilde()
    {
        char next = At(_pos + 1);
        bool standsAlone = next == '\0' || next == '/' || char.IsWhiteSpace(next);
        string? home = _lookup("HOME");
        if (!_inWord && standsAlone && home is not null)
        {
            StartQuotedWord();
            _word.Append(home);
        }
        else
        {
            StartWord();
            _word.Append('~');
        }
        _pos++;
    }

    private void StartWord()
    {
        if (!_inWord)
        {
            _inWord = true;
            _plain = true;
        }
        _hasContent = true;
    }

    private void StartQuotedWord()
    {
        StartWord();
        _plain = false;
    }

    private void EndWord()
    {
        if (!_inWord) return;
        if (_expectingTarget)
        {
            _redirections.Add(new Redirection(_targetFd, _word.ToString(), _targetAppend));
            _expectingTarget = false;
        }
        else
        {
            _argv.Add(_word.ToString());
        }
        _word.Clear();
        _inWord = false;
    }

    private void EndCommand()
    {
        _commands.Add(new Command(_argv, _redirections));
        _argv = [];
        _redirections = [];
        _hasContent = false;
    }
}
