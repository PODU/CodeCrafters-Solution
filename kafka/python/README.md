# A Kafka broker in Python

A Python port of my solution to the [CodeCrafters "Build your own Kafka"](https://app.codecrafters.io/courses/kafka/overview)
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

You'll need Python 3.14 and [uv](https://docs.astral.sh/uv/). Only the standard library is used.

```sh
./your_program.sh /tmp/server.properties
# or, without uv:
python -m app.main /tmp/server.properties
```

The broker listens on port 9092. It takes its log directory from `log.dirs` in the
properties file, and uses `/tmp/kraft-combined-logs` if there isn't one.

## How it fits together

| Module | What it does |
| --- | --- |
| `app/main.py` | Reads `log.dirs` from the properties file and starts the broker |
| `app/broker.py` | Accepts connections, one thread each. Reads size-prefixed requests, parses the header (v2) and routes by API key |
| `app/wire.py` | `WireReader` / `WireWriter`: big-endian integers, varints, compact strings, arrays and bytes, UUIDs, tagged fields |
| `app/cluster_metadata.py` | Parses `__cluster_metadata-0` on every request: `TopicRecord` (type 2) and `PartitionRecord` (type 3) |
| `app/record_batches.py` | Walks record batches, finds the next offset, rewrites base offsets |
| `app/api_versions.py`, `app/describe_topic_partitions.py`, `app/fetch.py`, `app/produce.py` | One module per API |

ApiVersions answers with response header v0; every other API uses header v1 (with an
empty tagged-field section).

**Storage:** partition logs live at `<log-dir>/<topic>-<partition>/00000000000000000000.log`.
`Produce` gives each batch the next free offset by rewriting its `baseOffset`, under a
global lock. That field sits outside the batch's CRC, so the checksum stays valid.
`Fetch` sends the log back exactly as stored.

## Limits

- **One file per partition:** only the first log segment is used.
- **Simple fetches:** `Fetch` returns the whole log, ignoring the requested offset and size limits.
- **No real cluster:** no replication, consumer groups, transactions or request
  validation beyond what the protocol needs.
