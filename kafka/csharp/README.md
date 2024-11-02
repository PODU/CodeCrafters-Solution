# A Kafka broker in C#

My take on the [CodeCrafters "Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
challenge, including all of its extensions. It speaks Kafka's binary wire protocol,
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

You'll need the .NET 9 SDK.

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `src/main.cs` | Reads `log.dirs` from the properties file and starts the broker |
| `Broker.cs` | Accepts connections, one thread each. Reads size-prefixed requests, parses the header and routes by API key |
| `WireReader.cs`, `WireWriter.cs` | The protocol's primitive types: big-endian integers, varints, compact strings and arrays, UUIDs, tagged fields |
| `ClusterMetadata.cs` | Parses the `__cluster_metadata` log on every request, using its `TopicRecord`s and `PartitionRecord`s |
| `RecordBatches.cs` | Reads record batches and works out the next offset in a log |
| `ApiVersions.cs`, `DescribeTopicPartitions.cs`, `Fetch.cs`, `Produce.cs` | One file per API |

Partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`. That
field sits outside the batch's CRC, so the checksum stays valid. `Fetch` sends the log
back exactly as stored, because Kafka's disk format and wire format are the same.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
