using System.Globalization;
using System.Text;

namespace CodecraftersRedis;

/// <summary>Members ordered by score, with ties broken by name (ordinal, so byte order).</summary>
public sealed class SortedSet
{
    private sealed class ByScoreThenName : IComparer<(double Score, string Name)>
    {
        public int Compare((double Score, string Name) a, (double Score, string Name) b)
        {
            int byScore = a.Score.CompareTo(b.Score);
            return byScore != 0 ? byScore : string.CompareOrdinal(a.Name, b.Name);
        }
    }

    // Two views of the same members: one to look up a score, one to keep the order.
    private readonly Dictionary<string, double> _scores = new();
    private readonly System.Collections.Generic.SortedSet<(double Score, string Name)> _ordered = new(new ByScoreThenName());

    /// <summary>True when the member is new, false when only its score changed.</summary>
    public bool Add(string name, double score)
    {
        bool existed = _scores.TryGetValue(name, out double previous);
        if (existed)
        {
            _ordered.Remove((previous, name));
        }
        _scores[name] = score;
        _ordered.Add((score, name));
        return !existed;
    }

    public bool Remove(string name)
    {
        if (!_scores.Remove(name, out double score))
        {
            return false;
        }
        _ordered.Remove((score, name));
        return true;
    }

    public double? Score(string name) => _scores.TryGetValue(name, out double score) ? score : null;

    /// <summary>Zero-based position, or null when the member isn't here.</summary>
    public int? Rank(string name)
    {
        if (!_scores.ContainsKey(name))
        {
            return null;
        }
        int position = 0;
        foreach (var member in _ordered)
        {
            if (member.Name == name)
            {
                return position;
            }
            position++;
        }
        return null;
    }

    public int Count => _scores.Count;

    /// <summary>Names from position start to stop, both included.</summary>
    public IEnumerable<string> Range(int start, int stop) =>
        _ordered.Skip(start).Take(stop - start + 1).Select(member => member.Name);

    public IReadOnlyDictionary<string, double> Scores => _scores;
}

public sealed class SortedSetCommands
{
    private readonly Database _db;

    public SortedSetCommands(Database db)
    {
        _db = db;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["ZADD"] = Add;
        handlers["ZRANK"] = (_, args) =>
        {
            int? rank = _db.Get<SortedSet>(args[1])?.Rank(args[2]);
            return rank == null ? Resp.NullBulk : Resp.Integer(rank.Value);
        };
        handlers["ZRANGE"] = Range;
        handlers["ZCARD"] = (_, args) => Resp.Integer(_db.Get<SortedSet>(args[1])?.Count ?? 0);
        handlers["ZSCORE"] = (_, args) =>
        {
            double? score = _db.Get<SortedSet>(args[1])?.Score(args[2]);
            return Resp.Bulk(score == null ? null : FormatNumber(score.Value));
        };
        handlers["ZREM"] = Remove;
    }

    private byte[] Add(Client client, List<string> args)
    {
        string key = args[1];
        var pairs = args.Skip(2).ToList();
        if (pairs.Count == 0 || pairs.Count % 2 != 0)
        {
            throw new WrongArity();
        }

        // Parse every score first so a bad one leaves the set untouched.
        var scores = new double[pairs.Count / 2];
        for (int i = 0; i < scores.Length; i++)
        {
            scores[i] = ParseScore(pairs[i * 2]);
        }

        var set = _db.Get<SortedSet>(key);
        if (set == null)
        {
            set = new SortedSet();
            _db.Put(key, set);
        }
        int added = 0;
        for (int i = 0; i < scores.Length; i++)
        {
            if (set.Add(pairs[i * 2 + 1], scores[i]))
            {
                added++;
            }
        }
        _db.Touch(key);
        return Resp.Integer(added);
    }

    private byte[] Range(Client client, List<string> args)
    {
        var set = _db.Get<SortedSet>(args[1]);
        if (set == null)
        {
            return Resp.EmptyArray;
        }
        var bounds = ListCommands.ResolveRange(long.Parse(args[2]), long.Parse(args[3]), set.Count);
        return bounds == null ? Resp.EmptyArray : Resp.BulkArray(set.Range(bounds.Value.Start, bounds.Value.Stop));
    }

    private byte[] Remove(Client client, List<string> args)
    {
        string key = args[1];
        var set = _db.Get<SortedSet>(key);
        if (set == null)
        {
            return Resp.Integer(0);
        }
        int removed = args.Skip(2).Count(member => set.Remove(member));
        if (set.Count == 0)
        {
            _db.Remove(key);
        }
        else if (removed > 0)
        {
            _db.Touch(key);
        }
        return Resp.Integer(removed);
    }

    private static double ParseScore(string text)
    {
        switch (text.ToLowerInvariant())
        {
            case "inf":
            case "+inf":
                return double.PositiveInfinity;
            case "-inf":
                return double.NegativeInfinity;
        }
        if (double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double score) && !double.IsNaN(score))
        {
            return score;
        }
        throw new CommandError("ERR value is not a valid float");
    }

    /// <summary>
    /// Prints a double the way Redis does: no exponent, no trailing ".0", and just
    /// enough digits to read back the same number. Geo scores like 3663832614298053
    /// have to come out whole, not as 3.663832614298053E+15.
    /// </summary>
    public static string FormatNumber(double value)
    {
        if (double.IsInfinity(value))
        {
            return value > 0 ? "inf" : "-inf";
        }
        if (value == Math.Round(value) && Math.Abs(value) < 1e17)
        {
            return ((long)value).ToString(CultureInfo.InvariantCulture);
        }
        // "R" is the shortest string that round-trips. Expand any exponent into plain digits.
        string shortest = value.ToString("R", CultureInfo.InvariantCulture);
        int e = shortest.IndexOfAny(new[] { 'E', 'e' });
        if (e < 0)
        {
            return shortest;
        }
        int exponent = int.Parse(shortest.Substring(e + 1), CultureInfo.InvariantCulture);
        string mantissa = shortest.Substring(0, e);
        bool negative = mantissa.StartsWith('-');
        if (negative)
        {
            mantissa = mantissa.Substring(1);
        }
        int dot = mantissa.IndexOf('.');
        string digits = dot < 0 ? mantissa : mantissa.Remove(dot, 1);
        int pointAt = (dot < 0 ? mantissa.Length : dot) + exponent;
        var plain = new StringBuilder();
        if (pointAt <= 0)
        {
            plain.Append("0.").Append('0', -pointAt).Append(digits);
        }
        else if (pointAt >= digits.Length)
        {
            plain.Append(digits).Append('0', pointAt - digits.Length);
        }
        else
        {
            plain.Append(digits, 0, pointAt).Append('.').Append(digits, pointAt, digits.Length - pointAt);
        }
        string result = plain.ToString();
        if (result.Contains('.'))
        {
            result = result.TrimEnd('0').TrimEnd('.');
        }
        return (negative ? "-" : "") + result;
    }
}
