namespace CodecraftersRedis;

public readonly record struct StreamId(long Millis, long Sequence) : IComparable<StreamId>
{
    public static readonly StreamId Zero = new(0, 0);
    public static readonly StreamId Max = new(long.MaxValue, long.MaxValue);

    public int CompareTo(StreamId other)
    {
        int byTime = Millis.CompareTo(other.Millis);
        return byTime != 0 ? byTime : Sequence.CompareTo(other.Sequence);
    }

    public override string ToString() => $"{Millis}-{Sequence}";
}

public sealed record StreamEntry(StreamId Id, List<string> Fields);

public sealed class RedisStream
{
    public List<StreamEntry> Entries { get; } = new();

    public StreamId LastId { get; set; } = StreamId.Zero;
}

public sealed class StreamCommands
{
    private readonly Database _db;

    public StreamCommands(Database db)
    {
        _db = db;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["XADD"] = Add;
        handlers["XRANGE"] = Range;
        handlers["XREAD"] = Read;
    }

    private byte[] Add(Client client, List<string> args)
    {
        string key = args[1];
        string requested = args[2];
        var fields = args.Skip(3).ToList();
        if (fields.Count == 0 || fields.Count % 2 != 0)
        {
            throw new WrongArity();
        }

        var stream = _db.Get<RedisStream>(key);
        // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
        var id = NextId(requested, stream?.LastId ?? StreamId.Zero);
        if (stream == null)
        {
            stream = new RedisStream();
            _db.Put(key, stream);
        }
        stream.Entries.Add(new StreamEntry(id, fields));
        stream.LastId = id;
        _db.Touch(key);
        return Resp.Bulk(id.ToString());
    }

    /// <summary>Handles the three ways to give an ID: 5-3, 5-* and *.</summary>
    private static StreamId NextId(string requested, StreamId last)
    {
        StreamId id;
        if (requested == "*")
        {
            long millis = Math.Max(Database.Now(), last.Millis);
            id = new StreamId(millis, millis == last.Millis ? last.Sequence + 1 : 0);
        }
        else
        {
            int dash = requested.IndexOf('-');
            long millis = ParsePart(dash < 0 ? requested : requested.Substring(0, dash));
            string sequence = dash < 0 ? "0" : requested.Substring(dash + 1);
            if (sequence == "*")
            {
                // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
                long next = millis == last.Millis ? last.Sequence + 1 : (millis == 0 ? 1 : 0);
                id = new StreamId(millis, next);
            }
            else
            {
                id = new StreamId(millis, ParsePart(sequence));
            }
        }

        if (id.CompareTo(StreamId.Zero) == 0)
        {
            throw new CommandError("ERR The ID specified in XADD must be greater than 0-0");
        }
        if (id.CompareTo(last) <= 0)
        {
            throw new CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item");
        }
        return id;
    }

    private byte[] Range(Client client, List<string> args)
    {
        var stream = _db.Get<RedisStream>(args[1]);
        var start = ParseBound(args[2], isEnd: false);
        var end = ParseBound(args[3], isEnd: true);
        if (stream == null)
        {
            return Resp.EmptyArray;
        }
        return Resp.Array(stream.Entries
            .Where(entry => entry.Id.CompareTo(start) >= 0 && entry.Id.CompareTo(end) <= 0)
            .Select(Encode));
    }

    /// <summary>XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ...</summary>
    private byte[] Read(Client client, List<string> args)
    {
        long? blockMillis = null;
        int streamsAt = -1;
        for (int i = 1; i < args.Count && streamsAt < 0; i++)
        {
            switch (args[i].ToUpperInvariant())
            {
                case "BLOCK":
                    blockMillis = long.Parse(args[++i]);
                    break;
                case "COUNT":
                    i++; // accepted, but we always return everything
                    break;
                case "STREAMS":
                    streamsAt = i;
                    break;
                default:
                    throw new CommandError("ERR syntax error");
            }
        }
        int remaining = args.Count - streamsAt - 1;
        if (streamsAt < 0 || remaining == 0 || remaining % 2 != 0)
        {
            throw new CommandError("ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.");
        }

        int count = remaining / 2;
        var keys = args.GetRange(streamsAt + 1, count);
        var after = new List<StreamId>();
        for (int i = 0; i < count; i++)
        {
            string id = args[streamsAt + 1 + count + i];
            // $ means "only what arrives from now on", so pin it to today's last ID.
            after.Add(id == "$" ? _db.Get<RedisStream>(keys[i])?.LastId ?? StreamId.Zero : ParseBound(id, isEnd: false));
        }

        long deadline = blockMillis is null or 0 ? long.MaxValue : Database.Now() + blockMillis.Value;
        while (true)
        {
            var found = NewEntries(keys, after);
            if (found.Count > 0)
            {
                return Resp.Array(found);
            }
            if (blockMillis == null || (deadline != long.MaxValue && deadline - Database.Now() <= 0))
            {
                return Resp.NullArray;
            }
            _db.AwaitChange(deadline);
        }
    }

    private List<byte[]> NewEntries(List<string> keys, List<StreamId> after)
    {
        var result = new List<byte[]>();
        for (int i = 0; i < keys.Count; i++)
        {
            var stream = _db.Get<RedisStream>(keys[i]);
            if (stream == null)
            {
                continue;
            }
            var entries = stream.Entries.Where(entry => entry.Id.CompareTo(after[i]) > 0).Select(Encode).ToList();
            if (entries.Count > 0)
            {
                result.Add(Resp.Array(new[] { Resp.Bulk(keys[i]), Resp.Array(entries) }));
            }
        }
        return result;
    }

    /// <summary>Range ends: - and + for the very start and end, and a bare time means all of its sequences.</summary>
    private static StreamId ParseBound(string text, bool isEnd)
    {
        if (text == "-")
        {
            return StreamId.Zero;
        }
        if (text == "+")
        {
            return StreamId.Max;
        }
        int dash = text.IndexOf('-');
        if (dash < 0)
        {
            return new StreamId(ParsePart(text), isEnd ? long.MaxValue : 0);
        }
        return new StreamId(ParsePart(text.Substring(0, dash)), ParsePart(text.Substring(dash + 1)));
    }

    private static long ParsePart(string text)
    {
        if (long.TryParse(text, out long value) && value >= 0)
        {
            return value;
        }
        throw new CommandError("ERR Invalid stream ID specified as stream command argument");
    }

    private static byte[] Encode(StreamEntry entry) =>
        Resp.Array(new[] { Resp.Bulk(entry.Id.ToString()), Resp.BulkArray(entry.Fields) });
}
