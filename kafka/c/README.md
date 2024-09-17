# A Kafka broker in C

My take on the [CodeCrafters "Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
challenge, including all of its extensions. It speaks Kafka's binary wire protocol,
reads the cluster's metadata from disk, and stores and serves messages in Kafka's own
log format. It targets Linux (POSIX sockets and pthreads) and uses no libraries.

## Supported APIs

| API | Key | Versions | What it does |
| --- | --- | --- | --- |
| Produce | 0 | 11 | Appends record batches to a partition's log, numbering their offsets |
| Fetch | 1 | 16 | Returns a partition's stored record batches |
| ApiVersions | 18 | 0 to 4 | Lists the APIs above |
| DescribeTopicPartitions | 75 | 0 | Topics and their partitions, read from the cluster metadata log |

## Running it

You'll need CMake and a C23 compiler (GCC 13+ or Clang 17+).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `main.c` | Reads `log.dirs` from the properties file and starts the broker |
| `broker.c`, `broker.h` | Accepts connections, one detached thread each. Reads size-prefixed requests, parses the header and routes by API key |
| `wire.c`, `wire.h` | The protocol's primitive types: big-endian integers, varints, compact strings and arrays, tagged fields. The reader never copies, and a short read sets a sticky `failed` flag that's checked once per request |
| `cluster_metadata.c` | Parses the `__cluster_metadata` log on every request, using its `TopicRecord`s and `PartitionRecord`s |
| `record_batches.c` | Walks record batches, works out the next offset in a log and rebases batches |
| `files.c` | Whole-file reads and `mkdir -p` |
| `api_versions.c`, `describe_topic_partitions.c`, `fetch.c`, `produce.c` | One file per API |

Partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, under a
global mutex. That field sits outside the batch's CRC, so the checksum stays valid.
`Fetch` sends the log back exactly as stored, because Kafka's disk format and wire
format are the same. A malformed request, or an unknown API key, closes the connection.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
