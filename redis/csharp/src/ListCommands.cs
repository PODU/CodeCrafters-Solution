using System.Globalization;

namespace CodecraftersRedis;

/// <summary>A list value.</summary>
public sealed class RedisList
{
    public List<string> Items { get; } = new();
}

public sealed class ListCommands
{
    private readonly Database _db;
    private readonly Action<List<string>> _writeLog;

    // Clients blocked in BLPOP, per key, in the order they started waiting.
    // Whoever has waited longest gets the next element.
    private readonly Dictionary<string, LinkedList<object>> _waiting = new();

    public ListCommands(Database db, Action<List<string>> writeLog)
    {
        _db = db;
        _writeLog = writeLog;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["RPUSH"] = (_, args) => Push(args, atFront: false);
        handlers["LPUSH"] = (_, args) => Push(args, atFront: true);
        handlers["LRANGE"] = Range;
        handlers["LLEN"] = (_, args) => Resp.Integer(ListAt(args[1])?.Items.Count ?? 0);
        handlers["LPOP"] = Pop;
        handlers["BLPOP"] = BlockingPop;
    }

    private byte[] Push(List<string> args, bool atFront)
    {
        string key = args[1];
        var values = args.Skip(2).ToList();
        if (values.Count == 0)
        {
            throw new WrongArity();
        }

        var list = ListAt(key);
        if (list == null)
        {
            list = new RedisList();
            _db.Put(key, list);
        }
        foreach (string value in values)
        {
            if (atFront)
            {
                list.Items.Insert(0, value); // so LPUSH a b c gives c b a, like Redis
            }
            else
            {
                list.Items.Add(value);
            }
        }
        _db.Touch(key);
        return Resp.Integer(list.Items.Count);
    }

    private byte[] Range(Client client, List<string> args)
    {
        var list = ListAt(args[1]);
        if (list == null)
        {
            return Resp.EmptyArray;
        }
        var bounds = ResolveRange(long.Parse(args[2]), long.Parse(args[3]), list.Items.Count);
        if (bounds == null)
        {
            return Resp.EmptyArray;
        }
        var (start, stop) = bounds.Value;
        return Resp.BulkArray(list.Items.GetRange(start, stop - start + 1));
    }

    private byte[] Pop(Client client, List<string> args)
    {
        string key = args[1];
        var list = ListAt(key);
        if (args.Count < 3)
        {
            return Resp.Bulk(list == null ? null : RemoveFirst(key, list, 1)[0]);
        }

        int count = int.Parse(args[2]);
        if (count < 0)
        {
            throw new CommandError("ERR value is out of range, must be positive");
        }
        return list == null ? Resp.NullArray : Resp.BulkArray(RemoveFirst(key, list, count));
    }

    private byte[] BlockingPop(Client client, List<string> args)
    {
        if (args.Count < 3)
        {
            throw new WrongArity();
        }
        var keys = args.GetRange(1, args.Count - 2);
        if (!double.TryParse(args[^1], NumberStyles.Float, CultureInfo.InvariantCulture, out double seconds))
        {
            throw new CommandError("ERR timeout is not a float or out of range");
        }
        if (seconds < 0)
        {
            throw new CommandError("ERR timeout is negative");
        }

        var ticket = new object();
        foreach (string key in keys)
        {
            if (!_waiting.TryGetValue(key, out var queue))
            {
                queue = new LinkedList<object>();
                _waiting[key] = queue;
            }
            queue.AddLast(ticket);
        }
        long deadline = seconds == 0 ? long.MaxValue : Database.Now() + (long)Math.Ceiling(seconds * 1000);
        try
        {
            while (true)
            {
                foreach (string key in keys)
                {
                    var list = ListAt(key);
                    if (list != null && ReferenceEquals(_waiting[key].First?.Value, ticket))
                    {
                        string value = RemoveFirst(key, list, 1)[0];
                        // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                        _writeLog(new List<string> { "LPOP", key });
                        return Resp.BulkArray(new[] { key, value });
                    }
                }
                if (deadline != long.MaxValue && deadline - Database.Now() <= 0)
                {
                    return Resp.NullArray;
                }
                _db.AwaitChange(deadline);
            }
        }
        finally
        {
            foreach (string key in keys)
            {
                if (_waiting.TryGetValue(key, out var queue))
                {
                    queue.Remove(ticket);
                    if (queue.Count == 0)
                    {
                        _waiting.Remove(key);
                    }
                }
            }
            _db.WakeWaiters(); // the next client in line may be able to go now
        }
    }

    private List<string> RemoveFirst(string key, RedisList list, int count)
    {
        int taken = Math.Min(count, list.Items.Count);
        var removed = list.Items.GetRange(0, taken);
        list.Items.RemoveRange(0, taken);
        if (list.Items.Count == 0)
        {
            _db.Remove(key); // Redis never keeps an empty list around
        }
        else
        {
            _db.Touch(key);
        }
        return removed;
    }

    private RedisList? ListAt(string key) => _db.Get<RedisList>(key);

    /// <summary>
    /// Turns Redis-style inclusive start and stop indexes, where negative values
    /// count back from the end, into real ones. Null means the range is empty.
    /// </summary>
    public static (int Start, int Stop)? ResolveRange(long start, long stop, int length)
    {
        if (start < 0)
        {
            start = Math.Max(0, length + start);
        }
        if (stop < 0)
        {
            stop = length + stop;
        }
        stop = Math.Min(stop, length - 1);
        if (start >= length || start > stop)
        {
            return null;
        }
        return ((int)start, (int)stop);
    }
}
