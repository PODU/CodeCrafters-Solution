# A Kafka broker in Ruby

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

You'll need Ruby 4.0 (standard library only).

```sh
./your_program.sh /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| File | What it does |
| --- | --- |
| `app/main.rb` | Reads `log.dirs` from the properties file and starts the broker |
| `app/broker.rb` | Accepts connections, one thread each; frames requests, parses the header, routes by API key |
| `app/wire.rb` | `WireReader` / `WireWriter` for the protocol's primitive types |
| `app/cluster_metadata.rb` | Parses `TopicRecord` and `PartitionRecord` values from the `__cluster_metadata` log |
| `app/record_batches.rb` | Reads record batches, works out the next offset, rewrites base offsets |
| `app/api_versions.rb`, `describe_topic_partitions.rb`, `fetch.rb`, `produce.rb` | One file per API |

**Storage:** partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, which sits
outside the batch's CRC, and `Fetch` sends the log back exactly as stored. Appends are
serialized by a single lock so concurrent producers never share offsets.

The Gemfile keeps the starter's `bindata` entry so `Gemfile.lock` stays valid; the code doesn't use it.

Haskell and Ruby aren't offered for the Kafka course, so this repo follows CodeCrafters' Redis-course starter layout.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
