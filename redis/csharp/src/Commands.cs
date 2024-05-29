namespace CodecraftersRedis;

/// <summary>Returns the encoded reply, or null when nothing should be sent back.</summary>
public delegate byte[]? Handler(Client client, List<string> args);

/// <summary>Routes each command to its handler, after the checks that apply to all of them.</summary>
public sealed class Commands
{
    /// <summary>These change data, so they get copied to replicas and the AOF.</summary>
    private static readonly HashSet<string> Writes = new()
    {
        "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD", "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP",
    };

    private static readonly HashSet<string> AllowedWhileSubscribed = new()
    {
        "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET",
    };

    private readonly Database _db;
    private readonly Config _config;
    private readonly PubSub _pubSub = new();
    private readonly Dictionary<string, Handler> _handlers = new();
    private Aof? _aof;

    // While replaying the AOF, writes must not be appended to it all over again.
    private bool _replaying;

    public Commands(Database db, Config config)
    {
        _db = db;
        _config = config;
        Replication = new Replication(db, config);

        new ServerCommands(config, Replication).Register(_handlers);
        new StringCommands(db).Register(_handlers);
        new BitmapCommands(db).Register(_handlers);
        new ListCommands(db, RecordWrite).Register(_handlers);
        new StreamCommands(db).Register(_handlers);
        new SortedSetCommands(db).Register(_handlers);
        new GeoCommands(db).Register(_handlers);
        _pubSub.Register(_handlers);
        Acl.Register(_handlers);
        Replication.Register(_handlers);
    }

    public Acl Acl { get; } = new();

    public Replication Replication { get; }

    /// <summary>Loads the AOF when it's switched on, and the RDB snapshot otherwise.</summary>
    public void RestorePersistedData()
    {
        if (_config.AppendOnly)
        {
            var replayer = new Client(null, true);
            _replaying = true;
            _aof = Aof.Open(_config, command =>
            {
                lock (_db.Sync)
                {
                    Execute(replayer, command);
                }
            });
            _replaying = false;
        }
        else
        {
            lock (_db.Sync)
            {
                Rdb.Load(Path.Combine(_config.Get("dir")!, _config.Get("dbfilename")!), _db);
            }
        }
    }

    public void LoadSnapshot(byte[] snapshot)
    {
        lock (_db.Sync)
        {
            Rdb.Load(snapshot, _db);
        }
    }

    public byte[]? Handle(Client client, List<string> args)
    {
        string name = args[0].ToUpperInvariant();

        if (!client.Authenticated && name != "AUTH")
        {
            return Resp.Error("NOAUTH Authentication required.");
        }
        if (client.IsSubscribed && !AllowedWhileSubscribed.Contains(name))
        {
            return Resp.Error($"ERR Can't execute '{args[0].ToLowerInvariant()}': only (P|S)SUBSCRIBE / " +
                              "(P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context");
        }

        switch (name)
        {
            case "MULTI":
                if (client.InTransaction)
                {
                    return Resp.Error("ERR MULTI calls can not be nested");
                }
                client.QueuedCommands = new List<List<string>>();
                client.TransactionRejected = false;
                return Resp.Ok;
            case "EXEC":
                return Exec(client);
            case "DISCARD":
                if (!client.InTransaction)
                {
                    return Resp.Error("ERR DISCARD without MULTI");
                }
                client.QueuedCommands = null;
                client.WatchedVersions.Clear();
                return Resp.Ok;
            case "WATCH":
                return Watch(client, args);
            case "UNWATCH":
                client.WatchedVersions.Clear();
                return Resp.Ok;
        }

        if (client.QueuedCommands != null)
        {
            if (!_handlers.ContainsKey(name))
            {
                // Redis refuses the whole transaction once a command in it can't even be queued.
                client.TransactionRejected = true;
                return Resp.Error($"ERR unknown command '{args[0]}'");
            }
            client.QueuedCommands.Add(args);
            return Resp.Simple("QUEUED");
        }
        lock (_db.Sync)
        {
            return Execute(client, args);
        }
    }

    /// <summary>Commands from our master: no auth, no transactions, and the caller decides what to reply.</summary>
    public void ExecuteFromMaster(Client master, List<string> args)
    {
        lock (_db.Sync)
        {
            Execute(master, args);
        }
    }

    public void Disconnected(Client client)
    {
        lock (_db.Sync)
        {
            _pubSub.UnsubscribeAll(client);
            Replication.Forget(client);
        }
    }

    private byte[] Watch(Client client, List<string> args)
    {
        if (client.InTransaction)
        {
            return Resp.Error("ERR WATCH inside MULTI is not allowed");
        }
        if (args.Count < 2)
        {
            return Resp.Error("ERR wrong number of arguments for 'watch' command");
        }
        lock (_db.Sync)
        {
            foreach (string key in args.Skip(1))
            {
                client.WatchedVersions[key] = _db.Version(key);
            }
        }
        return Resp.Ok;
    }

    private byte[] Exec(Client client)
    {
        var queued = client.QueuedCommands;
        if (queued == null)
        {
            return Resp.Error("ERR EXEC without MULTI");
        }
        client.QueuedCommands = null;
        if (client.TransactionRejected)
        {
            client.WatchedVersions.Clear();
            return Resp.Error("EXECABORT Transaction discarded because of previous errors.");
        }

        lock (_db.Sync)
        {
            // Any change to a watched key since WATCH, even setting it back to the
            // same value, means the transaction was built on stale data.
            bool stale = client.WatchedVersions.Any(watched => _db.Version(watched.Key) != watched.Value);
            client.WatchedVersions.Clear();
            if (stale)
            {
                return Resp.NullArray;
            }
            var replies = new List<byte[]>();
            foreach (var command in queued)
            {
                replies.Add(Execute(client, command) ?? Resp.NullBulk);
            }
            return Resp.Array(replies);
        }
    }

    /// <summary>Runs a single command. The caller must hold the database lock.</summary>
    private byte[]? Execute(Client client, List<string> args)
    {
        string name = args[0].ToUpperInvariant();
        if (!_handlers.TryGetValue(name, out var handler))
        {
            return Resp.Error($"ERR unknown command '{args[0]}'");
        }

        byte[]? reply;
        try
        {
            reply = handler(client, args);
        }
        catch (CommandError e)
        {
            return Resp.Error(e.Message);
        }
        catch (Exception e) when (e is ArgumentOutOfRangeException or WrongArity)
        {
            return Resp.Error($"ERR wrong number of arguments for '{name.ToLowerInvariant()}' command");
        }
        catch (Exception e) when (e is FormatException or OverflowException)
        {
            return Resp.Error("ERR value is not an integer or out of range");
        }

        if (Writes.Contains(name) && !Resp.IsError(reply))
        {
            RecordWrite(args);
        }
        return reply;
    }

    /// <summary>Hands a write to the AOF and to any replicas.</summary>
    private void RecordWrite(List<string> command)
    {
        if (_replaying)
        {
            return;
        }
        _aof?.Append(command);
        Replication.Propagate(command);
    }
}

/// <summary>Commands about the server itself rather than any data.</summary>
public sealed class ServerCommands
{
    private readonly Config _config;
    private readonly Replication _replication;

    public ServerCommands(Config config, Replication replication)
    {
        _config = config;
        _replication = replication;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["PING"] = Ping;
        handlers["ECHO"] = (_, args) => Resp.Bulk(args[1]);
        handlers["CONFIG"] = ConfigGet;
        handlers["INFO"] = (_, _) => Resp.Bulk(_replication.Info());
        // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
        handlers["COMMAND"] = (_, _) => Resp.EmptyArray;
    }

    private static byte[] Ping(Client client, List<string> args)
    {
        if (client.IsSubscribed)
        {
            return Resp.BulkArray(new[] { "pong", args.Count > 1 ? args[1] : "" });
        }
        return args.Count > 1 ? Resp.Bulk(args[1]) : Resp.Simple("PONG");
    }

    private byte[] ConfigGet(Client client, List<string> args)
    {
        if (!string.Equals(args[1], "GET", StringComparison.OrdinalIgnoreCase))
        {
            throw new CommandError($"ERR CONFIG subcommand '{args[1]}' isn't supported");
        }
        var pairs = new List<string>();
        foreach (string name in args.Skip(2))
        {
            string? value = _config.Get(name);
            if (value != null)
            {
                pairs.Add(name);
                pairs.Add(value);
            }
        }
        return Resp.BulkArray(pairs);
    }
}
