# A Redis server in PHP

A PHP 8 port of my [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
solution, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it. No Composer
packages: only the standard library (streams, `hash`, `pack`/`unpack`).

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

```sh
./your_program.sh --port 6379        # or: php app/main.php --port 6379
redis-cli -p 6379 ping
```

Flags: `--dir` and `--dbfilename` (RDB file to load), `--appendonly yes` (plus
`--appenddirname`, `--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

A single-threaded event loop (`stream_select` over the listener, every client
and the link to our master) runs one command at a time, so each is atomic.
PHP strings are byte strings, so values are binary-safe. Blocking commands
return a `Block`: the client's further input waits until it ends, the blocks are
retried (oldest first) after every change, and the select timeout comes from
the nearest deadline.

| File | What it does |
| --- | --- |
| `app/main.php`, `Server.php`, `Client.php` | Startup, the event loop, per-connection state and buffers |
| `app/Resp.php` | Building replies and parsing commands incrementally |
| `app/Commands.php`, `Block.php` | Routing, auth, subscribed mode, transactions, blocking, logging writes |
| `app/commands/*.php` | The commands themselves, grouped by area |
| `app/Database.php`, `SortedSet.php` | Keys, expiry, `WATCH` versions, value types |
| `app/Replication.php`, `ReplicaLink.php` | The master side and the replica side |
| `app/Rdb.php`, `Aof.php` | Persistence |
| `app/Config.php`, `Errors.php`, `Numbers.php` | Flags, argument parsing, number formatting |
