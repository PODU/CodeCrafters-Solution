# A Kafka broker in TypeScript

A TypeScript (Bun) port of my take on the
[CodeCrafters "Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
challenge, including all of its extensions. It speaks Kafka's binary wire protocol,
reads the cluster's metadata from disk, and stores and serves messages in Kafka's own
log format. No runtime dependencies.

## Supported APIs

| API | Key | Versions | What it does |
| --- | --- | --- | --- |
| Produce | 0 | 11 | Appends record batches to a partition's log, numbering their offsets |
| Fetch | 1 | 16 | Returns a partition's stored record batches |
| ApiVersions | 18 | 0 to 4 | Lists the APIs above |
| DescribeTopicPartitions | 75 | 0 | Topics and their partitions, read from the cluster metadata log |

## Running it

You'll need Bun 1.3.

```sh
./your_program.sh /tmp/server.properties
```

The code only uses erasable TypeScript syntax and `node:` modules, so it also runs
unchanged under Node.js 22.18+ (`node app/main.ts /tmp/server.properties`).

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `app/main.ts` | Reads `log.dirs` from the properties file and starts the broker |
| `app/broker.ts` | Accepts connections, frames size-prefixed requests (partial or several per chunk), parses the header and routes by API key |
| `app/request.ts` | API keys and the parsed request header |
| `app/wire.ts` | `WireReader` / `WireWriter`: big-endian integers, varints, compact strings/arrays/bytes, UUIDs, tagged fields |
| `app/cluster_metadata.ts` | Parses `__cluster_metadata-0` on every request (`TopicRecord`, `PartitionRecord`) |
| `app/record_batches.ts` | Reads record batches, finds the next offset, rewrites base offsets |
| `app/api_versions.ts`, `describe_topic_partitions.ts`, `fetch.ts`, `produce.ts` | One file per API |

**Storage:** partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, which sits
outside the batch's CRC. Appends use synchronous file I/O, so on the single JavaScript
thread two producers can never interleave. `Fetch` sends the log back exactly as stored.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
