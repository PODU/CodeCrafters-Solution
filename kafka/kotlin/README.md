# A Kafka broker in Kotlin

A Kotlin port of my [CodeCrafters "Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
broker, covering every stage including the extensions. It speaks Kafka's binary wire protocol,
reads the cluster's metadata from disk, and stores and serves messages in Kafka's own log format.

## Supported APIs

| API | Key | Versions | What it does |
| --- | --- | --- | --- |
| Produce | 0 | 11 | Appends record batches to a partition's log, numbering their offsets |
| Fetch | 1 | 16 | Returns a partition's stored record batches |
| ApiVersions | 18 | 0 to 4 | Lists the APIs above |
| DescribeTopicPartitions | 75 | 0 | Topics and their partitions, read from the cluster metadata log |

## Running it

You'll need Kotlin 2.3, Gradle and a JDK (the build asks for a Java 24 toolchain).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.
Sources live in `app/src/main/kotlin/`.

## How it fits together

| File | What it does |
| --- | --- |
| `App.kt` | Entry point: reads `log.dirs` from server.properties |
| `Broker.kt` | Accepts connections, one thread each. Reads size-prefixed requests, parses the header and routes by API key |
| `WireReader.kt`, `WireWriter.kt` | The protocol's primitive types: big-endian ints, varints, compact strings/arrays, UUIDs, tagged fields |
| `ClusterMetadata.kt` | Parses `TopicRecord` and `PartitionRecord` values from the `__cluster_metadata` log |
| `RecordBatches.kt` | Reads record batches and works out the next offset in a log |
| `ApiVersions.kt`, `DescribeTopicPartitions.kt`, `Fetch.kt`, `Produce.kt` | One file per API |

The wire format, metadata log and storage work exactly as in the Java version: compact
strings and arrays store length + 1, the `__cluster_metadata` log is re-read on every request,
`Produce` renumbers each batch's `baseOffset` (outside the CRC) under a lock before appending,
and `Fetch` returns the partition log byte for byte.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
