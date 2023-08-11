# A Redis server in Rust

A Rust port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it. Standard library only.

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

Each connection gets its own thread. Commands run one at a time under a single
`Mutex<State>`, so every command is atomic. Blocking commands (`BLPOP`,
`XREAD BLOCK`, `WAIT`) wait on a `Condvar`, which releases the lock, and every
command wakes all waiters when it finishes so they can check again. Values are
`Vec<u8>`, so any bytes a client sends come back out unchanged.

| File (in `src/`) | What it does |
| --- | --- |
| `main.rs`, `config.rs` | Startup and `--name value` settings |
| `server.rs`, `client.rs` | Shared state, the lock, connections and per-connection state |
| `reader.rs`, `resp.rs` | Reading and writing the wire protocol |
| `commands/mod.rs` | Routing, auth, subscribed mode, transactions, logging writes |
| `commands/*.rs` | The commands themselves, grouped by area |
| `db.rs`, `sorted_set.rs`, `stream.rs` | Keys, expiry, `WATCH` versions, and the value types |
| `commands/replication.rs`, `replica.rs` | The master side and the replica side |
| `rdb.rs`, `aof.rs` | Persistence |
| `sha256.rs`, `numfmt.rs`, `error.rs` | Password hashing, number formatting, command errors |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge, such as `SET NX` or `XREAD COUNT`.
