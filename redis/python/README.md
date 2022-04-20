# A Redis server in Python

A Python port of my [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
solution, covering all of the extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis clients can talk to it. Standard library only.

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

```sh
./your_program.sh --port 6379      # or: python -m app.main --port 6379
redis-cli -p 6379 ping
```

Flags: `--dir`/`--dbfilename` (RDB to load), `--appendonly yes` (plus `--appenddirname`,
`--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

Each connection gets its own thread. Commands run one at a time under a single
`threading.Condition` on the `Database`, so every command is atomic. Blocking
commands (`BLPOP`, `XREAD BLOCK`, `WAIT`) wait on that condition, which releases
the lock, and every change notifies it so they wake up and check again.
Values are Latin-1 `str`s (one char per byte), so any bytes round-trip exactly.

| File (in `app/`) | What it does |
| --- | --- |
| `main.py`, `server.py`, `client.py` | Startup, connections, per-connection state |
| `resp.py`, `parsing.py`, `errors.py` | Wire protocol, strict number parsing/formatting, error types |
| `commands.py` | Routing, auth, subscribed mode, transactions, logging writes |
| `*_commands.py`, `pubsub.py`, `acl.py` | The commands themselves, grouped by area |
| `database.py`, `sorted_set.py`, `stream.py` | Keyspace with expiry and WATCH versions; value types |
| `replication.py`, `replica_link.py` | Master side and replica side |
| `rdb.py`, `aof.py` | Persistence |

## Limits

- RDB files can only hold string values; a master always sends an empty snapshot.
- No `PSUBSCRIBE`, and few options beyond the challenge (`SET NX`, `ZADD XX`, `XREAD COUNT`...).
