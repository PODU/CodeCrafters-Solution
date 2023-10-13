# A Redis server in Go

A Go port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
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

Each connection gets its own goroutine. Commands run one at a time under a single
mutex on the keyspace, so every command is atomic. Blocking commands (`BLPOP`,
`XREAD BLOCK`, `WAIT`) release the mutex and wait on a channel that is closed and
replaced on every change, with a timer for timeouts. Handlers report errors by
panicking with a typed error that the dispatcher turns into an error reply.

| File (in `app/`) | What it does |
| --- | --- |
| `main.go`, `config.go` | Startup and `--name value` settings |
| `server.go`, `client.go` | Connections and the state for each one |
| `reader.go`, `resp.go` | Reading and writing the wire protocol |
| `commands.go` | Routing, auth, subscribed mode, transactions, logging writes |
| `cmd_*.go`, `glob.go`, `zset.go` | The commands themselves, grouped by area |
| `pubsub.go`, `acl.go` | Pub/sub and users |
| `db.go` | Keys, expiry, the versions behind `WATCH`, and change notification |
| `replication.go`, `replica.go` | The master side and the replica side |
| `rdb.go`, `aof.go` | Persistence |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge, such as `SET NX` or `XREAD COUNT`.
