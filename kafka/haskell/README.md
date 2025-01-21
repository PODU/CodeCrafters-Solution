# A Kafka broker in Haskell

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

You'll need GHC 9.8 via Stack (resolver lts-23.18).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `app/Main.hs` | Reads `log.dirs` from the properties file and starts the broker |
| `app/Broker.hs` | `network-simple`'s `serve` gives each connection a thread; frames requests and routes by API key |
| `app/Request.hs` | The request header (v2) and API keys |
| `app/WireReader.hs`, `app/WireWriter.hs` | A small `Reader` parser monad and `Builder`-based writer for the primitive types |
| `app/ClusterMetadata.hs` | Parses `TopicRecord` and `PartitionRecord` values from the `__cluster_metadata` log |
| `app/RecordBatches.hs` | Reads record batches, works out the next offset, rewrites base offsets |
| `app/ApiVersions.hs`, `DescribeTopicPartitions.hs`, `Fetch.hs`, `Produce.hs` | One module per API; an `MVar` serializes appends |

**Storage:** partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, which sits
outside the batch's CRC, and `Fetch` sends the log back exactly as stored. Appends are
serialized by a single lock so concurrent producers never share offsets.

Haskell and Ruby aren't offered for the Kafka course, so this repo adapts CodeCrafters' Redis-course starter layout.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
