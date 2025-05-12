# A Redis server in Scala

A Scala 3 take on the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, covering the base stages and every extension. It speaks RESP, so
`redis-cli` and ordinary client libraries can talk to it.

- **Basics:** PING, ECHO, SET/GET with PX/EX expiry, INCR, DEL, TYPE, KEYS, CONFIG GET
- **Data types:** lists (with blocking BLPOP), streams (XADD, XRANGE, blocking XREAD), sorted sets, geospatial commands, bitmaps
- **Transactions:** MULTI, EXEC, DISCARD, plus WATCH/UNWATCH
- **Pub/sub and auth:** SUBSCRIBE, PUBLISH, UNSUBSCRIBE; ACL WHOAMI/GETUSER/SETUSER and AUTH
- **Persistence:** loads RDB snapshots; append-only file with manifest and replay
- **Replication:** master and replica roles, PSYNC, propagation, REPLCONF GETACK and WAIT

## Running it

You'll need a JDK and [scala-cli](https://scala-cli.virtuslab.org/).

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Flags: `--port`, `--dir` + `--dbfilename` (RDB to load), `--appendonly yes` (with
`--appenddirname`, `--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

One thread per connection. Every command runs inside `db.lock.synchronized`, so
commands are atomic, the way real Redis runs them on one thread. Blocking
commands `wait()` on that lock and every change calls `notifyAll()`.

Strings are Latin-1, so each char is exactly one byte and binary data survives.

All files are in `src/main/scala/codecrafters_redis/`:

| File | What it does |
| --- | --- |
| `App.scala`, `Listener.scala` | Entry point (`codecrafters_redis.Server`) and connections |
| `Resp.scala` | Reply encoding and the command reader |
| `Database.scala` | Config, per-connection state, keyspace, expiry, WATCH versions |
| `Commands.scala` | Routing, auth checks, subscribed mode, transactions, write logging, server commands |
| `StringCommands.scala` | Strings, KEYS and bitmaps |
| `ListCommands.scala`, `StreamCommands.scala`, `SortedSet.scala`, `GeoCommands.scala` | Data types |
| `PubSub.scala` | Pub/sub and ACL/AUTH |
| `Replication.scala`, `Persistence.scala` | Master/replica sides; RDB and AOF |
