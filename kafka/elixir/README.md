# A Kafka broker in Elixir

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

You'll need Elixir 1.19 / OTP (no dependencies).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `lib/main.ex` | `CLI` reads `log.dirs`; `Broker` is the application: a listener task plus one supervised task per connection |
| `lib/wire_reader.ex`, `lib/wire_writer.ex` | Binary pattern matching for decoding, iodata for encoding |
| `lib/cluster_metadata.ex` | Parses `TopicRecord` and `PartitionRecord` values from the `__cluster_metadata` log |
| `lib/record_batches.ex` | Reads record batches, works out the next offset, rewrites base offsets |
| `lib/api_versions.ex`, `describe_topic_partitions.ex`, `fetch.ex`, `produce.ex` | One module per API; `Produce.AppendLock` (an Agent) serializes appends |

**Storage:** partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, which sits
outside the batch's CRC, and `Fetch` sends the log back exactly as stored. Appends are
serialized by a single lock so concurrent producers never share offsets.

Framing uses `:gen_tcp`'s `{:packet, 4}` mode, which matches Kafka's 4-byte big-endian size prefix in both directions.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
