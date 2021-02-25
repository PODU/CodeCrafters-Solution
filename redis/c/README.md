# A Redis server in C

A C port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it. C23, POSIX sockets
and pthreads, no other dependencies (SHA-256 for ACL passwords is built in).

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

Each connection gets its own thread. Commands run one at a time under one global
mutex, so every command is atomic. Blocking commands (`BLPOP`, `XREAD BLOCK`,
`WAIT`) wait on a condition variable with `pthread_cond_timedwait`, and every change
to the data broadcasts it. Values are length-counted byte strings, so any bytes go
in and come out untouched. Clients are reference counted, so pub/sub channels and
the replica list can hold on to them safely.

| File (in `src/`) | What it does |
| --- | --- |
| `main.c`, `config.c` | Startup and `--name value` settings |
| `server.c`, `client.c` | Connections and the state for each one |
| `resp.c` | Reading and writing the wire protocol |
| `commands.c` | Routing, auth, subscribed mode, transactions, logging writes |
| `cmd_*.c`, `geo.c`, `zset.c` | The commands themselves, grouped by area |
| `pubsub.c`, `acl.c`, `sha256.c` | Pub/sub, users and password hashing |
| `db.c`, `dict.c`, `util.c` | Keys, expiry, the versions behind `WATCH`; hash map; strings and buffers |
| `replication.c` | The master side and the replica side |
| `rdb.c`, `aof.c` | Persistence |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge, such as `SET NX` or `XREAD COUNT`.
