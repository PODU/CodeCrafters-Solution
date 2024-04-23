# A Redis server in C++

A C++23 port of my solution to the [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
challenge, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it. Standard library
and POSIX sockets only (SHA-256 for passwords is implemented in `sha256.cpp`).

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

Needs CMake, a C++23 compiler (GCC 14) and vcpkg (`VCPKG_ROOT` set). Linux only.

```sh
./your_program.sh --port 6379
redis-cli -p 6379 ping
```

Useful flags: `--dir` and `--dbfilename` (RDB file to load), `--appendonly yes`
(plus `--appenddirname`, `--appendfilename`, `--appendfsync`), and
`--replicaof "host port"`. To have CodeCrafters test it, run `codecrafters submit`.

## How it fits together

Each connection gets its own `std::thread`. Commands run one at a time under a
single `std::mutex` on the keyspace, so every command is atomic. Blocking commands
(`BLPOP`, `XREAD BLOCK`, `WAIT`) wait on a `condition_variable_any` tied to that
mutex, and every change calls `notify_all()`, so they wake up and check again.
Clients are held by `shared_ptr`, since pub/sub and the replica list point at them.
Values are a `std::variant`; strings are `std::string` used as raw byte buffers.

| File (in `src/`) | What it does |
| --- | --- |
| `main`, `config`, `server`, `net` | Startup, `--name value` settings, accepting connections |
| `client`, `resp_reader`, `resp` | Per-connection state, reading and writing the wire protocol |
| `commands` | Routing, auth, subscribed mode, transactions, logging writes |
| `basic_commands` | Server commands, strings and bitmaps |
| `list_commands`, `stream_commands`, `sorted_set_commands` | Lists, streams, sorted sets and geo |
| `pubsub`, `acl`, `sha256` | Pub/sub, users and password hashing |
| `database`, `sorted_set` | Keys, expiry, `WATCH` versions, change notification |
| `replication`, `replica_link` | The master side and the replica side |
| `rdb`, `aof` | Persistence |
| `util` | Number parsing/formatting and glob matching |

## Limits

- **RDB:** files can only hold string values.
- **Master snapshot:** a master always sends replicas an empty snapshot.
- **Unsupported:** `PSUBSCRIBE`, and most options outside the challenge, such as `SET NX` or `XREAD COUNT`.
