# A Redis server in Haskell

A Haskell port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it. It uses only the
packages the starter already declares (no crypto package: SHA-256 is written out).

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Useful flags: `--dir` and `--dbfilename` (RDB file to load), `--appendonly yes`
(plus `--appenddirname`, `--appendfilename`, `--appendfsync`), and
`--replicaof "host port"`. To have CodeCrafters test it, run `codecrafters submit`.

## How it fits together

Each connection gets its own `forkIO` thread. Commands run one at a time under a
single `MVar` lock, so every command is atomic, and the keyspace lives in `IORef`s
of strict `Map`s with `ByteString` values (binary safe). Blocking commands (`BLPOP`,
`XREAD BLOCK`, `WAIT`) release the lock and wait in STM for a change counter that
every write bumps, with `registerDelay` for timeouts. Handlers report errors by
throwing a `CommandError`, which the dispatcher turns into an error reply.

| File (in `app/`) | What it does |
| --- | --- |
| `Main.hs`, `Redis/Config.hs` | Startup and `--name value` settings |
| `Redis/Server.hs`, `Redis/Client.hs` | Connections and the state for each one |
| `Redis/Resp.hs` | Reading (incrementally) and writing the wire protocol |
| `Redis/Commands.hs` | Routing, auth, subscribed mode, transactions, logging writes |
| `Redis/Commands/*.hs` | The commands themselves, grouped by area |
| `Redis/Database.hs` | Keys, expiry, `WATCH` versions, the lock and change signal |
| `Redis/Replication.hs`, `Redis/ReplicaLink.hs` | The master side and the replica side |
| `Redis/Rdb.hs`, `Redis/Aof.hs` | Persistence |
| `Redis/Numbers.hs`, `Redis/Sha256.hs`, `Redis/Sys.hs` | Number formats, SHA-256, a few POSIX calls |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge, such as `SET NX` or `XREAD COUNT`.
