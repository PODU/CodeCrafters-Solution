namespace CodecraftersRedis;

/// <summary>Thrown from inside a command. The message goes back to the client as an error reply.</summary>
public sealed class CommandError : Exception
{
    public CommandError(string message) : base(message) { }

    public static CommandError WrongType() =>
        new("WRONGTYPE Operation against a key holding the wrong kind of value");
}

/// <summary>Thrown when a command has too few arguments.</summary>
public sealed class WrongArity : Exception { }

/// <summary>Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET.</summary>
public sealed class Config
{
    private readonly Dictionary<string, string> _values = new()
    {
        ["port"] = "6379",
        ["dir"] = Path.GetFullPath(Directory.GetCurrentDirectory()),
        ["dbfilename"] = "dump.rdb",
        ["appendonly"] = "no",
        ["appenddirname"] = "appendonlydir",
        ["appendfilename"] = "appendonly.aof",
        ["appendfsync"] = "everysec",
    };

    public static Config FromArgs(string[] args)
    {
        var config = new Config();
        for (int i = 0; i + 1 < args.Length; i += 2)
        {
            if (args[i].StartsWith("--", StringComparison.Ordinal))
            {
                config._values[args[i].Substring(2).ToLowerInvariant()] = args[i + 1];
            }
        }
        return config;
    }

    /// <summary>Null for settings we've never heard of.</summary>
    public string? Get(string name) => _values.TryGetValue(name.ToLowerInvariant(), out var value) ? value : null;

    public int Port => int.Parse(_values["port"]);

    public bool AppendOnly => string.Equals(_values["appendonly"], "yes", StringComparison.OrdinalIgnoreCase);

    /// <summary>"host port" when we're a replica, otherwise null.</summary>
    public string? ReplicaOf => Get("replicaof");
}

/// <summary>Everything we track about one connection.</summary>
public sealed class Client
{
    private readonly Stream? _output;
    private readonly object _writeLock = new();

    /// <summary>output is null for internal work like replaying the AOF, where nobody's listening.</summary>
    public Client(Stream? output, bool authenticated)
    {
        _output = output;
        Authenticated = authenticated;
    }

    public bool Authenticated { get; set; }

    public string Username { get; set; } = "default";

    /// <summary>Commands waiting for EXEC. Null when we're not inside MULTI.</summary>
    public List<List<string>>? QueuedCommands { get; set; }

    /// <summary>Set when something sent during MULTI couldn't be queued, which dooms the EXEC.</summary>
    public bool TransactionRejected { get; set; }

    /// <summary>Key to the version it had when WATCH was called.</summary>
    public Dictionary<string, long> WatchedVersions { get; } = new();

    public List<string> Channels { get; } = new();

    /// <summary>For a replica connected to us: how far into our stream it says it has got.</summary>
    public long AcknowledgedOffset { get; set; }

    public bool InTransaction => QueuedCommands != null;

    public bool IsSubscribed => Channels.Count > 0;

    /// <summary>Locked because other connections write here too, for PUBLISH and replication.</summary>
    public void Send(byte[] bytes)
    {
        if (_output == null)
        {
            return;
        }
        lock (_writeLock)
        {
            try
            {
                _output.Write(bytes, 0, bytes.Length);
                _output.Flush();
            }
            catch (Exception e) when (e is IOException or ObjectDisposedException)
            {
                // The reading side will notice the broken connection and clean up.
            }
        }
    }
}

/// <summary>
/// The keyspace. Like real Redis, only one command runs at a time: callers hold
/// <see cref="Sync"/>. Blocking commands Monitor.Wait on it, and every change
/// pulses it so that they can check again.
/// </summary>
public sealed class Database
{
    public readonly object Sync = new();

    private readonly Dictionary<string, object> _values = new();
    private readonly Dictionary<string, long> _expiresAt = new();

    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    private readonly Dictionary<string, long> _versions = new();

    public static long Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    /// <summary>The value, or null if the key is missing or has expired.</summary>
    public object? Get(string key)
    {
        if (_expiresAt.TryGetValue(key, out long deadline) && deadline <= Now())
        {
            _values.Remove(key);
            _expiresAt.Remove(key);
        }
        return _values.TryGetValue(key, out var value) ? value : null;
    }

    /// <summary>Same as Get(key), but complains if the key holds some other kind of value.</summary>
    public T? Get<T>(string key) where T : class
    {
        object? value = Get(key);
        if (value == null)
        {
            return null;
        }
        return value as T ?? throw CommandError.WrongType();
    }

    /// <summary>Stores a value and leaves any expiry alone. SET clears it separately.</summary>
    public void Put(string key, object value)
    {
        _values[key] = value;
        Touch(key);
    }

    public void ExpireAt(string key, long? deadline)
    {
        if (deadline.HasValue)
        {
            _expiresAt[key] = deadline.Value;
        }
        else
        {
            _expiresAt.Remove(key);
        }
    }

    public bool Remove(string key)
    {
        bool existed = Get(key) != null;
        _values.Remove(key);
        _expiresAt.Remove(key);
        if (existed)
        {
            Touch(key);
        }
        return existed;
    }

    /// <summary>Call after changing a value in place, like pushing onto a list.</summary>
    public void Touch(string key)
    {
        _versions[key] = Version(key) + 1;
        WakeWaiters();
    }

    public void WakeWaiters() => Monitor.PulseAll(Sync);

    /// <summary>Waits for a change, releasing the lock meanwhile. long.MaxValue means forever. Hold the lock.</summary>
    public void AwaitChange(long deadline)
    {
        if (deadline == long.MaxValue)
        {
            Monitor.Wait(Sync);
            return;
        }
        long remaining = deadline - Now();
        if (remaining > 0)
        {
            // Monitor.Wait rejects timeouts over int.MaxValue ms. Waking early is harmless: callers re-check.
            Monitor.Wait(Sync, (int)Math.Min(remaining, int.MaxValue));
        }
    }

    public long Version(string key) => _versions.TryGetValue(key, out long version) ? version : 0;

    public List<string> Keys() => _values.Keys.ToList().Where(key => Get(key) != null).ToList();

    public string TypeOf(string key) => Get(key) switch
    {
        null => "none",
        string => "string",
        RedisList => "list",
        SortedSet => "zset",
        RedisStream => "stream",
        _ => "unknown",
    };
}
