# A Redis server in Java

My take on the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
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

You'll need Java 25 and Maven.

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Useful flags:

| Flag | What it does |
| --- | --- |
| `--dir`, `--dbfilename` | RDB file to load at startup |
| `--appendonly yes` | Turns on the append-only file. Also takes `--appenddirname`, `--appendfilename` and `--appendfsync` |
| `--replicaof "host port"` | Starts as a replica of that master |

To have CodeCrafters test it, run `codecrafters submit`.

## How it fits together

Each connection gets its own thread. Commands then run one at a time, under a
single lock on `Database`, which is how real Redis behaves with its single thread.
That keeps every command atomic without any further locking.

Blocking commands (`BLPOP`, `XREAD BLOCK` and `WAIT`) `wait()` on that same lock,
and every change to the data calls `notifyAll()`, so they wake up and check again.

Strings are stored as Latin-1, where every char is one byte. Any bytes a client
sends come back out exactly as they went in, and bitmaps can work with the raw bits.

| File | What it does |
| --- | --- |
| `Server`, `Client` | Connections and the state for each one |
| `RespReader`, `Resp` | Reading and writing the wire protocol |
| `Commands` | Routing, auth, subscribed mode, transactions, and logging writes |
| `*Commands`, `PubSub`, `Acl` | The commands themselves, grouped by area |
| `Database` | Keys, expiry, and the version counters behind `WATCH` |
| `Replication`, `ReplicaLink` | The master side and the replica side |
| `Rdb`, `Aof` | Persistence |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot instead of its real data.
- **Unsupported:** `PSUBSCRIBE`, plus most command options outside the challenge, such as `SET NX`, `ZADD XX` and `XREAD COUNT`.
