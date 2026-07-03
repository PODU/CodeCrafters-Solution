# A Kafka broker in Rust

A port of my CodeCrafters ["Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
broker, including all of its extensions. It speaks Kafka's binary wire protocol,
reads the cluster's metadata from disk, and stores and serves messages in Kafka's own
log format.

## Supported APIs

| API | Key | Versions | What it does |
| --- | --- | --- | --- |
| Produce | 0 | 11 | Appends record batches to a partition's log, numbering their offsets |
| Fetch | 1 | 16 | Returns a partition's stored record batches |
| ApiVersions | 18 | 0 to 4 | Lists the APIs above |
| DescribeTopicPartitions | 75 | 0 | Topics and their partitions, read from the cluster metadata log |

## Running it

You'll need Cargo (Rust 1.96, edition 2024).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `src/main.rs` | Reads `log.dirs` from the properties file and starts the broker |
| `src/broker.rs` | Accepts connections, one thread each; frames requests, parses the header, routes by API key |
| `src/wire.rs` | `Reader` / `Writer` for the protocol's primitive types (ints, varints, compact strings/arrays, tagged fields) |
| `src/cluster_metadata.rs` | Parses `TopicRecord` and `PartitionRecord` values from the `__cluster_metadata` log |
| `src/record_batches.rs` | Reads record batches, works out the next offset, rewrites base offsets |
| `src/api_versions.rs`, `describe_topic_partitions.rs`, `fetch.rs`, `produce.rs` | One module per API |

**Storage:** partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, which sits
outside the batch's CRC, and `Fetch` sends the log back exactly as stored. Appends are
serialized by a single lock so concurrent producers never share offsets.

Errors use `anyhow`; any malformed request drops just that connection. `Cargo.toml` keeps the
starter's `bytes` and `thiserror` entries so `Cargo.lock` stays in step; the code only uses `anyhow`.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
