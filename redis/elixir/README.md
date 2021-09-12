# A Redis server in Elixir

An Elixir/OTP port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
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

You'll need Elixir 1.18+ (CodeCrafters uses 1.19).

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Useful flags: `--dir` / `--dbfilename` (RDB file to load), `--appendonly yes`
(plus `--appenddirname`, `--appendfilename`, `--appendfsync`), and
`--replicaof "host port"` to start as a replica.

## How it fits together

`CLI.main/1` (the escript entry point) parses the flags, starts `Redis.Store`
under the application's supervisor and runs the accept loop. Each connection is
its own process; it parses commands and hands them, in order, to the store.

`Redis.Store` is a single GenServer that owns all state, so every command is
atomic, the way real Redis is single-threaded. It also writes every reply, so
replies, pub/sub messages and propagated writes never overtake each other.
Blocking commands defer their `GenServer.reply` until a later command satisfies
them or a timer fires.

| File | What it does |
| --- | --- |
| `lib/main.ex` | `Server` (the OTP application) and `CLI` (escript entry) |
| `redis/listener.ex`, `connection.ex` | Accepting clients, one process per connection |
| `redis/store.ex`, `blocking.ex` | The state-owning GenServer and blocked clients |
| `redis/resp.ex` | Reading and writing the wire protocol |
| `redis/commands.ex` | Routing, auth, subscribed mode, transactions, logging writes |
| `redis/commands/*.ex` | The commands themselves, grouped by area |
| `redis/db.ex`, `state.ex`, `sorted_set.ex` | Keys, expiry, WATCH versions, data structures |
| `redis/replication.ex`, `replica_link.ex` | The master side and the replica side |
| `redis/rdb.ex`, `aof.ex` | Persistence |
| `redis/num.ex`, `glob.ex`, `config.ex`, `support.ex` | Number parsing/formatting, KEYS patterns, flags, helpers |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot instead of its real data.
- **Unsupported:** `PSUBSCRIBE`, plus most command options outside the challenge, such as `SET NX`, `ZADD XX` and `XREAD COUNT`.
