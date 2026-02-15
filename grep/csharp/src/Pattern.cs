namespace codecrafters_grep;

public sealed class PatternException(string message) : Exception(message);

/// <summary>Where a match starts and ends, end exclusive.</summary>
public readonly record struct Match(int Start, int End);

/// <summary>
/// A small backtracking regex engine. It understands literals, <c>.</c>, <c>\d</c>, <c>\w</c>,
/// <c>\s</c> (and their opposites), <c>[classes]</c>, <c>^</c> and <c>$</c>, groups with <c>|</c>,
/// the quantifiers <c>* + ? {n} {n,} {n,m}</c>, and backreferences like <c>\1</c>.
///
/// Matching is continuation-passing: each node matches what it can and then hands the rest of
/// the line to "whatever comes next". When that fails, the node tries its next option. That
/// gets greedy quantifiers and backreferences right without special cases.
///
/// Text is a line of Unicode code points, so <c>.</c> never splits a character in two.
/// </summary>
public sealed class Pattern
{
    private readonly Node _root;
    private readonly int _groupCount;
    private readonly bool _hasBackreferences;

    private Pattern(Node root, int groupCount, bool hasBackreferences)
    {
        _root = root;
        _groupCount = groupCount;
        _hasBackreferences = hasBackreferences;
    }

    public static Pattern Compile(string pattern)
    {
        var parser = new Parser(ToCodePoints(pattern));
        var root = parser.ParseAlternation();
        if (parser.Position < parser.Text.Length)
        {
            throw new PatternException("Unmatched ) or \\)");
        }
        if (parser.MaxBackreference > parser.GroupCount)
        {
            throw new PatternException("Invalid back reference");
        }
        return new Pattern(root, parser.GroupCount, parser.MaxBackreference > 0);
    }

    public static int[] ToCodePoints(string text) => text.EnumerateRunes().Select(rune => rune.Value).ToArray();

    /// <summary>
    /// The leftmost match that starts at or after <paramref name="from"/>, or null. Among matches
    /// starting at the same place, the first one the pattern reaches wins.
    /// </summary>
    public Match? Find(int[] text, int from)
    {
        // Shared by every start, since what follows an outermost repetition is the same each time.
        // A backreference makes the outcome depend on what groups captured, so then nothing is remembered.
        var failed = _hasBackreferences ? null : new HashSet<(Node, int, int)>();
        for (var start = from; start <= text.Length; start++)
        {
            var end = start;
            if (_root.Match(new Attempt(text, _groupCount, failed), start, position => { end = position; return true; }))
            {
                return new Match(start, end);
            }
        }
        return null;
    }

    /// <summary>The state of one matching attempt: the text, plus what each group captured.</summary>
    private sealed class Attempt
    {
        public readonly int[] Text;
        public readonly int[] GroupStart;
        public readonly int[] GroupEnd;

        /// <summary>Where outermost repetitions are already known to fail, or null to remember nothing.</summary>
        public readonly HashSet<(Node, int, int)>? Failed;

        public Attempt(int[] text, int groupCount, HashSet<(Node, int, int)>? failed)
        {
            Text = text;
            GroupStart = Enumerable.Repeat(-1, groupCount + 1).ToArray();
            GroupEnd = new int[groupCount + 1];
            Failed = failed;
        }
    }

    private abstract class Node
    {
        public abstract bool Match(Attempt attempt, int position, Func<int, bool> next);
    }

    /// <summary>Anything that consumes exactly one character.</summary>
    private sealed class CharTest(Func<int, bool> accepts) : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next) =>
            position < attempt.Text.Length && accepts(attempt.Text[position]) && next(position + 1);
    }

    private sealed class StartOfLine : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next) =>
            position == 0 && next(position);
    }

    private sealed class EndOfLine : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next) =>
            position == attempt.Text.Length && next(position);
    }

    private sealed class Sequence(List<Node> parts) : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next) =>
            MatchFrom(0, attempt, position, next);

        private bool MatchFrom(int index, Attempt attempt, int position, Func<int, bool> next)
        {
            if (index == parts.Count)
            {
                return next(position);
            }
            return parts[index].Match(attempt, position, after => MatchFrom(index + 1, attempt, after, next));
        }
    }

    private sealed class Alternation(List<Node> options) : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next)
        {
            foreach (var option in options)
            {
                if (option.Match(attempt, position, next))
                {
                    return true;
                }
            }
            return false;
        }
    }

    /// <summary>A (...) group, which remembers what it matched for backreferences.</summary>
    private sealed class Group(int number, Node body) : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next)
        {
            var previousStart = attempt.GroupStart[number];
            var previousEnd = attempt.GroupEnd[number];
            return body.Match(attempt, position, after =>
            {
                attempt.GroupStart[number] = position;
                attempt.GroupEnd[number] = after;
                if (next(after))
                {
                    return true;
                }
                // This path failed, so what it captured mustn't leak into the next one we try.
                attempt.GroupStart[number] = previousStart;
                attempt.GroupEnd[number] = previousEnd;
                return false;
            });
        }
    }

    /// <summary>\1, \2 and so on: the exact text a group matched earlier.</summary>
    private sealed class Backreference(int number) : Node
    {
        public override bool Match(Attempt attempt, int position, Func<int, bool> next)
        {
            var start = attempt.GroupStart[number];
            if (start < 0)
            {
                return false; // the group hasn't matched anything yet
            }
            var length = attempt.GroupEnd[number] - start;
            if (position + length > attempt.Text.Length)
            {
                return false;
            }
            for (var i = 0; i < length; i++)
            {
                if (attempt.Text[position + i] != attempt.Text[start + i])
                {
                    return false;
                }
            }
            return next(position + length);
        }
    }

    /// <summary>body{min,max}, greedy: take as many as possible, then give them back one at a time.</summary>
    private sealed class Repeat(Node body, int min, int max) : Node
    {
        /// <summary>Set when this sits inside another repetition, so what follows it changes from call to call.</summary>
        public bool Nested;

        // Without memory, (a+)+c tries every way of splitting the a's between the two + before
        // giving up. What follows is fixed for one call (for the whole line, if not nested), so a
        // count and position that failed once will fail again.
        public override bool Match(Attempt attempt, int position, Func<int, bool> next) =>
            MatchCount(0, attempt, position, next, attempt.Failed == null ? null : Nested ? [] : attempt.Failed);

        private bool MatchCount(int count, Attempt attempt, int position, Func<int, bool> next, HashSet<(Node, int, int)>? failed)
        {
            // Past the minimum, more of an unbounded repetition changes nothing.
            (Node, int, int) key = (this, max == int.MaxValue ? Math.Min(count, min) : count, position);
            if (failed != null && failed.Contains(key))
            {
                return false;
            }
            // A repetition that matched nothing would loop forever, so it only
            // counts while we still owe the minimum.
            if (count < max && body.Match(attempt, position, after =>
                    (after != position || count < min) && MatchCount(count + 1, attempt, after, next, failed)))
            {
                return true;
            }
            if (count >= min && next(position))
            {
                return true;
            }
            failed?.Add(key);
            return false;
        }
    }

    // ASCII only, like grep in the C locale: \w doesn't cover accented letters.
    private static bool IsDigit(int ch) => ch is >= '0' and <= '9';
    private static bool IsWord(int ch) => ch == '_' || IsDigit(ch) || ch is >= 'a' and <= 'z' || ch is >= 'A' and <= 'Z';
    private static bool IsSpace(int ch) => ch == ' ' || ch is >= 0x09 and <= 0x0D;

    private static Func<int, bool>? ShorthandClass(int letter) => letter switch
    {
        'd' => IsDigit,
        'D' => ch => !IsDigit(ch),
        'w' => IsWord,
        'W' => ch => !IsWord(ch),
        's' => IsSpace,
        'S' => ch => !IsSpace(ch),
        _ => null,
    };

    private sealed class Parser(int[] text)
    {
        public readonly int[] Text = text;
        public int Position;
        public int GroupCount;
        public int MaxBackreference;
        private readonly List<Repeat> _repeats = [];

        private int Peek() => Position < Text.Length ? Text[Position] : -1;

        /// <summary>a|b|c, up to a closing ) or the end of the pattern.</summary>
        public Node ParseAlternation()
        {
            var options = new List<Node> { ParseSequence() };
            while (Peek() == '|')
            {
                Position++;
                options.Add(ParseSequence());
            }
            return options.Count == 1 ? options[0] : new Alternation(options);
        }

        private Node ParseSequence()
        {
            var parts = new List<Node>();
            while (Position < Text.Length && Peek() != '|' && Peek() != ')')
            {
                if (parts.Count == 0 && Peek() is '*' or '+' or '?')
                {
                    Position++; // repeats nothing, so GNU grep -E reads *a as plain a
                    continue;
                }
                var firstInside = _repeats.Count;
                parts.Add(ParseQuantifiers(ParseAtom(), firstInside));
            }
            return parts.Count == 1 ? parts[0] : new Sequence(parts);
        }

        private Node ParseQuantifiers(Node atom, int firstInside)
        {
            while (Position < Text.Length)
            {
                switch (Peek())
                {
                    case '*':
                        atom = Repeated(atom, 0, int.MaxValue, firstInside);
                        break;
                    case '+':
                        atom = Repeated(atom, 1, int.MaxValue, firstInside);
                        break;
                    case '?':
                        atom = Repeated(atom, 0, 1, firstInside);
                        break;
                    case '{':
                        if (ParseBraces() is not { } bounds)
                        {
                            return atom; // not a real quantifier, so the { stays an ordinary character
                        }
                        atom = Repeated(atom, bounds.Min, bounds.Max, firstInside);
                        continue;
                    default:
                        return atom;
                }
                Position++;
            }
            return atom;
        }

        /// <summary>Wraps <paramref name="atom"/> in a repetition. Any repetition made since <paramref name="firstInside"/> is inside it.</summary>
        private Repeat Repeated(Node atom, int min, int max, int firstInside)
        {
            for (var i = firstInside; i < _repeats.Count; i++)
            {
                _repeats[i].Nested = true;
            }
            var repeat = new Repeat(atom, min, max);
            _repeats.Add(repeat);
            return repeat;
        }

        /// <summary>Reads digits from <paramref name="cursor"/> on; null if there are none.</summary>
        private int? ReadNumber(ref int cursor)
        {
            long value = 0;
            var start = cursor;
            while (cursor < Text.Length && Text[cursor] is >= '0' and <= '9')
            {
                value = Math.Min(value * 10 + (Text[cursor] - '0'), int.MaxValue);
                cursor++;
            }
            return cursor == start ? null : (int)value;
        }

        /// <summary>{n}, {n,} or {n,m}. Leaves the position alone and returns null if it's none of those.</summary>
        private (int Min, int Max)? ParseBraces()
        {
            var cursor = Position + 1;
            if (ReadNumber(ref cursor) is not int min)
            {
                return null;
            }
            var max = min;
            if (cursor < Text.Length && Text[cursor] == ',')
            {
                cursor++;
                max = ReadNumber(ref cursor) ?? int.MaxValue; // {n,} has no upper limit
            }
            if (cursor >= Text.Length || Text[cursor] != '}')
            {
                return null;
            }
            if (max < min)
            {
                throw new PatternException("Invalid content of \\{\\}");
            }
            Position = cursor + 1;
            return (min, max);
        }

        private Node ParseAtom()
        {
            var c = Text[Position++];
            switch (c)
            {
                case '(':
                {
                    var number = ++GroupCount; // numbered by where the ( is, so outer groups come first
                    var body = ParseAlternation();
                    if (Peek() != ')')
                    {
                        throw new PatternException("Unmatched ( or \\(");
                    }
                    Position++;
                    return new Group(number, body);
                }
                case '[':
                    return ParseClass();
                case '.':
                    return new CharTest(ch => ch != '\n');
                case '^':
                    return new StartOfLine();
                case '$':
                    return new EndOfLine();
                case '\\':
                {
                    if (Position >= Text.Length)
                    {
                        throw new PatternException("Trailing backslash");
                    }
                    var escaped = Text[Position++];
                    if (escaped is >= '1' and <= '9')
                    {
                        var number = escaped - '0';
                        MaxBackreference = Math.Max(MaxBackreference, number);
                        return new Backreference(number);
                    }
                    return new CharTest(ShorthandClass(escaped) ?? (ch => ch == escaped));
                }
                default:
                    return new CharTest(ch => ch == c);
            }
        }

        /// <summary>[abc], [^abc], [a-z0-9_], and \d or \w inside the brackets.</summary>
        private Node ParseClass()
        {
            var negated = Peek() == '^';
            if (negated)
            {
                Position++;
            }

            var members = new List<Func<int, bool>>();
            var first = true;
            while (true)
            {
                if (Position >= Text.Length)
                {
                    throw new PatternException("Unmatched [, [^, [:, [., or [=");
                }
                var c = Text[Position++];
                if (c == ']' && !first)
                {
                    break; // a ] straight after [ or [^ is just a character
                }
                first = false;

                if (c == '\\' && Position < Text.Length)
                {
                    var escaped = Text[Position++];
                    members.Add(ShorthandClass(escaped) ?? (ch => ch == escaped));
                }
                else if (Peek() == '-' && Position + 1 < Text.Length && Text[Position + 1] != ']')
                {
                    var to = Text[Position + 1];
                    if (to < c)
                    {
                        throw new PatternException("Invalid range end");
                    }
                    Position += 2;
                    members.Add(ch => ch >= c && ch <= to);
                }
                else
                {
                    members.Add(ch => ch == c);
                }
            }
            return new CharTest(ch => members.Any(member => member(ch)) != negated);
        }
    }
}
