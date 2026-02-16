# A Kafka broker in Scala

A Scala port of my [CodeCrafters "Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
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

You'll need Scala 3 and [scala-cli](https://scala-cli.virtuslab.org/).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `Main.scala` | Entry point: reads `log.dirs` from server.properties |
| `Broker.scala` | Accepts connections, one thread each. Reads size-prefixed requests, parses the header and routes by API key |
| `Wire.scala` | `WireReader` and `WireWriter`: big-endian ints, varints, compact strings/arrays, UUIDs, tagged fields |
| `ClusterMetadata.scala` | Parses `TopicRecord` and `PartitionRecord` values from the `__cluster_metadata` log |
| `RecordBatches.scala` | Reads record batches and works out the next offset in a log |
| `ApiVersions.scala`, `DescribeTopicPartitions.scala`, `Fetch.scala`, `Produce.scala` | One file per API |

All sources live in `src/main/scala/codecrafters_kafka/`.

The wire format, metadata log and storage work exactly as in the Java version: compact
strings and arrays store length + 1, the `__cluster_metadata` log is re-read on every request,
`Produce` renumbers each batch's `baseOffset` (outside the CRC) under a lock before appending,
and `Fetch` returns the partition log byte for byte.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
