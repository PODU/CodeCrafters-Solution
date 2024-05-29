# A Redis server in C#

A C# (.NET) take on the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, covering the base stages and every extension. It speaks RESP, so
`redis-cli` and ordinary client libraries can talk to it.

- **Basics:** PING, ECHO, SET/GET with PX/EX expiry, INCR, DEL, TYPE, KEYS, CONFIG GET
- **Data types:** lists (with blocking BLPOP), streams (XADD, XRANGE, blocking XREAD), sorted sets, geospatial commands, bitmaps
- **Transactions:** MULTI, EXEC, DISCARD, plus WATCH/UNWATCH
- **Pub/sub and auth:** SUBSCRIBE, PUBLISH, UNSUBSCRIBE; ACL WHOAMI/GETUSER/SETUSER and AUTH
- **Persistence:** loads RDB snapshots; append-only file with manifest and replay
- **Replication:** master and replica roles, PSYNC, propagation, REPLCONF GETACK and WAIT

## Running it

You'll need the .NET 10 SDK.

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Flags: `--port`, `--dir` + `--dbfilename` (RDB to load), `--appendonly yes` (with
`--appenddirname`, `--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

One thread per connection. Every command runs inside `lock (db.Sync)`, so
commands are atomic, the way real Redis runs them on one thread. Blocking
commands `Monitor.Wait` on that lock and every change calls `Monitor.PulseAll`.

Strings are Latin-1, so each char is exactly one byte and binary data survives.

| File (in `src/`) | What it does |
| --- | --- |
| `Program.cs`, `Server.cs` | Startup and connections |
| `Resp.cs` | Reply encoding and the command reader |
| `Core.cs` | Config, per-connection state, keyspace, expiry, WATCH versions |
| `Commands.cs` | Routing, auth checks, subscribed mode, transactions, write logging, server commands |
| `StringCommands.cs` | Strings, KEYS and bitmaps |
| `ListCommands.cs`, `StreamCommands.cs`, `SortedSetCommands.cs`, `GeoCommands.cs` | Data types |
| `PubSub.cs` | Pub/sub and ACL/AUTH |
| `Replication.cs`, `Persistence.cs` | Master/replica sides; RDB and AOF |
