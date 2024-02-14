# A Redis server in JavaScript

A Node.js port of my [CodeCrafters "Build your own Redis"](https://app.codecrafters.io/courses/redis/overview)
solution, including all of its extensions. It speaks the real wire protocol, so
`redis-cli` and ordinary Redis client libraries can talk to it. Only Node
built-ins are used (`net`, `fs`, `crypto`).

What it covers:

- **Basics:** strings with expiry, `INCR` and `KEYS`
- **Data types:** lists (including blocking `BLPOP`), streams (`XADD`, `XRANGE`, blocking `XREAD`), sorted sets, geospatial commands and bitmaps
- **Transactions:** `MULTI`, `EXEC` and `DISCARD`, with `WATCH` for optimistic locking
- **Messaging and security:** pub/sub, plus users and passwords through `ACL` and `AUTH`
- **Persistence:** reads RDB files and keeps an append-only file
- **Replication:** works as master or replica, including `WAIT`

## Running it

```sh
./your_program.sh --port 6379        # or: node app/main.js --port 6379
redis-cli -p 6379 ping
```

Flags: `--dir` and `--dbfilename` (RDB file to load), `--appendonly yes` (plus
`--appenddirname`, `--appendfilename`, `--appendfsync`), `--replicaof "host port"`.

## How it fits together

Everything runs on Node's single event loop, so each command is atomic. Values
are latin1 strings (one char per byte), which keeps them binary-safe. Blocking
commands return a `Block`; the client stops reading input until it ends, and
after every change the waiting blocks are retried, oldest first, with timers for
their timeouts.

| File | What it does |
| --- | --- |
| `app/main.js`, `server.js`, `client.js` | Startup, connections, per-connection state |
| `app/parser.js`, `resp.js` | Reading and writing the wire protocol |
| `app/commands.js`, `block.js` | Routing, auth, subscribed mode, transactions, blocking, logging writes |
| `app/commands/*.js` | The commands themselves, grouped by area |
| `app/database.js`, `sortedset.js`, `stream.js` | Keys, expiry, `WATCH` versions, value types |
| `app/replication.js`, `replicaLink.js` | The master side and the replica side |
| `app/rdb.js`, `aof.js` | Persistence |
| `app/config.js`, `errors.js`, `numbers.js` | Flags, argument parsing, number formatting |
