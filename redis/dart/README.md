# A Redis server in Dart

A Dart port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it.

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

You'll need Dart 3.11. There are no package dependencies.

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Useful flags: `--dir` and `--dbfilename` (RDB file to load), `--appendonly yes`
(plus `--appenddirname`, `--appendfilename`, `--appendfsync`), and
`--replicaof "host port"` to start as a replica.

## How it fits together

Everything runs on a single isolate's event loop, so commands run one at a time
and are atomic, like real Redis. Blocking commands (`BLPOP`, `XREAD BLOCK`,
`WAIT`) park a check plus a `Completer`; after every command the checks run again,
oldest waiter first. Strings are Latin-1 (one char per byte), so any bytes go
back out exactly as they came in.

| File (`lib/src/`) | What it does |
| --- | --- |
| `server.dart`, `client.dart` | Listening, connections, and per-connection state |
| `resp_parser.dart`, `resp.dart` | Reading and writing the wire protocol |
| `commands.dart` | Routing, auth, subscribed mode, transactions, logging writes |
| `*_commands.dart`, `pubsub.dart`, `acl.dart` | The commands, grouped by area |
| `database.dart`, `blocking.dart` | Keys, expiry, `WATCH` versions; blocked clients |
| `replication.dart`, `replica_link.dart` | Master side and replica side |
| `rdb.dart`, `aof.dart` | Persistence |
| `numbers.dart`, `sha256.dart` | Java-style number parsing/printing; SHA-256 for passwords |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge (`SET NX`, `ZADD XX`, `XREAD COUNT`).
