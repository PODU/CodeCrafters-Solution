# A Redis server in Kotlin

A Kotlin take on the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, covering the base stages and every extension. It speaks RESP, so
`redis-cli` and ordinary client libraries can talk to it.

- **Basics:** PING, ECHO, SET/GET with PX/EX expiry, INCR, DEL, TYPE, KEYS, CONFIG GET
- **Data types:** lists (with blocking BLPOP), streams (XADD, XRANGE, blocking XREAD), sorted sets, geospatial commands, bitmaps
- **Transactions:** MULTI, EXEC, DISCARD, plus WATCH/UNWATCH
- **Pub/sub and auth:** SUBSCRIBE, PUBLISH, UNSUBSCRIBE; ACL WHOAMI/GETUSER/SETUSER and AUTH
- **Persistence:** loads RDB snapshots; append-only file with manifest and replay
- **Replication:** master and replica roles, PSYNC, propagation, REPLCONF GETACK and WAIT

## Running it

You'll need a JDK and Gradle (or `kotlinc`).

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Flags: `--port`, `--dir` + `--dbfilename` (RDB to load), `--appendonly yes` (with
`--appenddirname`, `--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

One thread per connection. Every command runs while holding the single
`ReentrantLock` in `Database`, so commands are atomic. Blocking commands wait on
a `Condition` of that lock, and every change to the data signals it.

Strings are Latin-1, so each char is exactly one byte and binary data survives.

| File | What it does |
| --- | --- |
| `App.kt`, `Server.kt`, `Config.kt` | Startup, accepting connections, flags |
| `Resp.kt`, `Client.kt` | Wire protocol and per-connection state |
| `Commands.kt` | Routing, auth checks, subscribed mode, transactions, write logging |
| `StringCommands.kt` | Server, string and bitmap commands |
| `ListCommands.kt`, `StreamCommands.kt`, `SortedSet.kt`, `GeoCommands.kt` | Data types |
| `PubSub.kt` | Pub/sub and ACL/AUTH |
| `Database.kt` | Keyspace, expiry, WATCH versions, the lock |
| `Replication.kt`, `Persistence.kt` | Master/replica sides; RDB and AOF |
