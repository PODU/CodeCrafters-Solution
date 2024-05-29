using System.Net.Sockets;

namespace CodecraftersRedis;

/// <summary>The master's side of replication: handshakes, forwarding writes, and WAIT.</summary>
public sealed class Replication
{
    private const string ReplicationId = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb";

    // A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
    private static readonly byte[] EmptySnapshot = Convert.FromBase64String(
        "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==");

    private static readonly byte[] GetAck = Resp.BulkArray(new[] { "REPLCONF", "GETACK", "*" });

    private readonly Database _db;
    private readonly bool _isReplica;
    private readonly List<Client> _replicas = new();

    /// <summary>How many bytes we've streamed to replicas since starting up.</summary>
    private long _offset;

    public Replication(Database db, Config config)
    {
        _db = db;
        _isReplica = config.ReplicaOf != null;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["REPLCONF"] = Replconf;
        handlers["PSYNC"] = Psync;
        handlers["WAIT"] = WaitForReplicas;
    }

    public string Info() =>
        "# Replication\r\n" +
        "role:" + (_isReplica ? "slave" : "master") + "\r\n" +
        "connected_slaves:" + _replicas.Count + "\r\n" +
        "master_replid:" + ReplicationId + "\r\n" +
        "master_repl_offset:" + _offset + "\r\n";

    private byte[]? Replconf(Client client, List<string> args)
    {
        if (args[1].Equals("ACK", StringComparison.OrdinalIgnoreCase))
        {
            // A replica answering our GETACK. WAIT might be waiting for exactly this.
            client.AcknowledgedOffset = long.Parse(args[2]);
            _db.WakeWaiters();
            return null;
        }
        return Resp.Ok; // listening-port and capa are only informational
    }

    /// <summary>We always do a full resync: say so, then send the whole (empty) snapshot.</summary>
    private byte[] Psync(Client client, List<string> args)
    {
        _replicas.Add(client);
        return Resp.Concat(new[]
        {
            Resp.Simple($"FULLRESYNC {ReplicationId} {_offset}"),
            Resp.Bytes("$" + EmptySnapshot.Length + "\r\n"),
            EmptySnapshot,
        });
    }

    public void Propagate(List<string> command)
    {
        if (_replicas.Count == 0)
        {
            return;
        }
        byte[] encoded = Resp.BulkArray(command);
        foreach (var replica in _replicas)
        {
            replica.Send(encoded);
        }
        _offset += encoded.Length;
    }

    public void Forget(Client client) => _replicas.Remove(client);

    /// <summary>WAIT numreplicas timeout: how many replicas have everything we've sent so far?</summary>
    private byte[] WaitForReplicas(Client client, List<string> args)
    {
        int wanted = int.Parse(args[1]);
        long timeoutMillis = long.Parse(args[2]);

        // Nothing's been written yet, so every replica is trivially up to date.
        if (_offset == 0 || _replicas.Count == 0)
        {
            return Resp.Integer(_replicas.Count);
        }

        long target = _offset;
        foreach (var replica in _replicas)
        {
            replica.Send(GetAck);
        }
        _offset += GetAck.Length;

        long deadline = timeoutMillis == 0 ? long.MaxValue : Database.Now() + timeoutMillis;
        while (CaughtUp(target) < wanted)
        {
            if (deadline != long.MaxValue && deadline - Database.Now() <= 0)
            {
                break;
            }
            _db.AwaitChange(deadline);
        }
        return Resp.Integer(CaughtUp(target));
    }

    private int CaughtUp(long target) => _replicas.Count(replica => replica.AcknowledgedOffset >= target);

    public static bool IsGetAck(List<string> command) =>
        command.Count >= 2 &&
        command[0].Equals("REPLCONF", StringComparison.OrdinalIgnoreCase) &&
        command[1].Equals("GETACK", StringComparison.OrdinalIgnoreCase);
}

/// <summary>The replica's side: connect to the master, do the handshake, then apply whatever it sends.</summary>
public sealed class ReplicaLink
{
    private readonly string _masterHost;
    private readonly int _masterPort;
    private readonly int _ourPort;
    private readonly Commands _commands;

    public ReplicaLink(string masterHost, int masterPort, int ourPort, Commands commands)
    {
        _masterHost = masterHost;
        _masterPort = masterPort;
        _ourPort = ourPort;
        _commands = commands;
    }

    public void Run()
    {
        try
        {
            using var tcp = new TcpClient(_masterHost, _masterPort) { NoDelay = true };
            var stream = tcp.GetStream();
            var reader = new RespReader(stream);

            // Each step waits for the master's answer before moving on.
            Send(stream, "PING");
            reader.ReadLine();
            Send(stream, "REPLCONF", "listening-port", _ourPort.ToString());
            reader.ReadLine();
            Send(stream, "REPLCONF", "capa", "psync2");
            reader.ReadLine();
            Send(stream, "PSYNC", "?", "-1");
            reader.ReadLine(); // +FULLRESYNC <id> <offset>
            _commands.LoadSnapshot(reader.ReadSnapshot());

            FollowMaster(new Client(stream, true), reader);
        }
        catch (Exception e)
        {
            // Catch everything: an unhandled exception on any .NET thread takes the whole process down.
            Console.WriteLine("Lost the connection to the master: " + e.Message);
        }
    }

    /// <summary>
    /// From here on the master streams its writes. We apply them without replying,
    /// except to GETACK, which asks how many bytes we've processed so far.
    /// </summary>
    private void FollowMaster(Client master, RespReader reader)
    {
        long processed = 0;
        while (true)
        {
            long before = reader.BytesRead;
            var command = reader.ReadCommand();
            if (command == null)
            {
                return;
            }
            if (Replication.IsGetAck(command))
            {
                // The answer leaves out this GETACK itself, which is still being processed.
                master.Send(Resp.BulkArray(new[] { "REPLCONF", "ACK", processed.ToString() }));
            }
            else if (command.Count > 0)
            {
                _commands.ExecuteFromMaster(master, command);
            }
            processed += reader.BytesRead - before;
        }
    }

    private static void Send(Stream stream, params string[] command)
    {
        byte[] bytes = Resp.BulkArray(command);
        stream.Write(bytes, 0, bytes.Length);
        stream.Flush();
    }
}
