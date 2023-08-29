# A Redis server in Ruby

A Ruby port of my [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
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
./your_program.sh --port 6379      # or: bundle exec ruby app/main.rb --port 6379
redis-cli -p 6379 ping
```

Flags: `--dir`/`--dbfilename` (RDB to load), `--appendonly yes` (plus `--appenddirname`,
`--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

Each connection gets its own thread. Commands run one at a time under a single
`Mutex` on the `Database`, so every command is atomic. Blocking commands (`BLPOP`,
`XREAD BLOCK`, `WAIT`) wait on a `ConditionVariable`, which releases the lock, and
every change broadcasts on it so they wake up and check again. Ruby's `Mutex` isn't
re-entrant, so the lock is taken only at the entry points in `Commands`.
Every string is binary (`ASCII-8BIT`), so any bytes round-trip exactly.

| File (in `app/`) | What it does |
| --- | --- |
| `main.rb`, `server.rb`, `client.rb`, `config.rb` | Startup, connections, per-connection state, flags |
| `resp.rb`, `numbers.rb`, `errors.rb` | Wire protocol, strict number parsing/formatting, error types |
| `commands.rb` | Routing, auth, subscribed mode, transactions, logging writes |
| `*_commands.rb`, `pub_sub.rb`, `acl.rb` | The commands themselves, grouped by area |
| `database.rb`, `zset.rb`, `stream.rb` | Keyspace with expiry and WATCH versions; value types |
| `replication.rb`, `replica_link.rb` | Master side and replica side |
| `rdb.rb`, `aof.rb` | Persistence |

## Limits

- RDB files can only hold string values; a master always sends an empty snapshot.
- No `PSUBSCRIBE`, and few options beyond the challenge (`SET NX`, `ZADD XX`, `XREAD COUNT`...).
