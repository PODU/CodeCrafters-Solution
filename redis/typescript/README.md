# A Redis server in TypeScript

A TypeScript port of my [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
solution, covering the challenge and all of its extensions. It speaks the real wire
protocol, so `redis-cli` and ordinary client libraries can talk to it. No runtime
dependencies: just Bun (or Node) and its built-in `node:` modules.

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

```sh
./your_program.sh --port 6379          # bun run app/main.ts
node --experimental-strip-types app/main.ts --port 6379   # also works on Node 22.6+
redis-cli -p 6379 ping
```

Flags: `--dir` and `--dbfilename` (RDB file to load), `--appendonly yes` (plus
`--appenddirname`, `--appendfilename`, `--appendfsync`), and `--replicaof "host port"`.

## How it fits together

Everything runs on one event loop, so commands never interleave and each is atomic.
Blocking commands (`BLPOP`, `XREAD BLOCK`, `WAIT`) return a `Blocked` value; the
client is parked and its later input waits, and parked clients are re-checked
(oldest first) after every command, or answered by a timer when time runs out.
Values are Buffers, and keys are Latin-1 strings, so any bytes round-trip exactly.

| File | What it does |
| --- | --- |
| `app/main.ts` | Entry point |
| `app/server.ts`, `app/client.ts` | Connections and per-connection state |
| `app/parser.ts`, `app/resp.ts`, `app/args.ts` | Reading and writing the wire protocol |
| `app/commands/router.ts` | Routing, auth, subscribed mode, transactions, logging writes |
| `app/commands/*.ts` | The commands themselves, grouped by area |
| `app/blocking.ts` | Parked clients for blocking commands |
| `app/database.ts`, `app/sortedSet.ts`, `app/stream.ts` | Keyspace, expiry, `WATCH` versions, data types |
| `app/commands/replication.ts`, `app/replicaLink.ts` | Master side and replica side |
| `app/rdb.ts`, `app/aof.ts` | Persistence |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge, such as `SET NX` and `XREAD COUNT`.
