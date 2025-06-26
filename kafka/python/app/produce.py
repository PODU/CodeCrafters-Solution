"""Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs."""

import threading
from dataclasses import dataclass
from pathlib import Path

from . import record_batches
from .cluster_metadata import LOG_FILE_NAME, ClusterMetadata, Topic
from .wire import WireReader, WireWriter

NO_ERROR = 0
UNKNOWN_TOPIC_OR_PARTITION = 3

# Serialises appends, so concurrent producers never hand out the same offset.
_append_lock = threading.Lock()


@dataclass
class PartitionData:
    index: int
    records: bytes | None


@dataclass
class TopicData:
    name: str
    partitions: list[PartitionData]


def respond(request, metadata: ClusterMetadata, log_directory: Path) -> bytes:
    body = request.body
    body.compact_string()  # transactional_id
    body.int16()  # acks
    body.int32()  # timeout_ms
    topics = _parse_topics(body)

    response = WireWriter()
    response.unsigned_varint(len(topics) + 1)
    for topic in topics:
        response.compact_string(topic.name)
        response.unsigned_varint(len(topic.partitions) + 1)
        for partition in topic.partitions:
            _write_partition_result(response, metadata.topic_named(topic.name), topic.name, partition, log_directory)
        response.empty_tagged_fields()
    return (response.int32(0)  # throttle_time_ms
            .empty_tagged_fields()
            .to_bytes())


def _write_partition_result(response: WireWriter, topic: Topic | None, topic_name: str,
                            partition: PartitionData, log_directory: Path) -> None:
    if topic is None or topic.partition(partition.index) is None:
        (response.int32(partition.index)
         .int16(UNKNOWN_TOPIC_OR_PARTITION)
         .int64(-1)  # base_offset
         .int64(-1)  # log_append_time_ms
         .int64(-1))  # log_start_offset
    else:
        base_offset = _append(log_directory, topic_name, partition)
        (response.int32(partition.index)
         .int16(NO_ERROR)
         .int64(base_offset)
         .int64(-1)  # log_append_time_ms: -1 means the producer's own timestamps were kept
         .int64(0))  # log_start_offset: we never delete old records
    (response.unsigned_varint(1)  # no per-record errors
     .compact_string(None)  # error_message
     .empty_tagged_fields())


def _append(log_directory: Path, topic_name: str, partition: PartitionData) -> int:
    """Appends the batches to the partition's log, numbered to follow on from
    what's already there, and returns the offset of the first new record."""
    with _append_lock:
        directory = log_directory / f"{topic_name}-{partition.index}"
        log = directory / LOG_FILE_NAME
        directory.mkdir(parents=True, exist_ok=True)
        base_offset = record_batches.next_offset(log.read_bytes()) if log.is_file() else 0
        if partition.records is not None:
            with log.open("ab") as f:
                f.write(record_batches.with_base_offset(partition.records, base_offset))
        return base_offset


def _parse_topics(body: WireReader) -> list[TopicData]:
    topics = []
    for _ in range(body.compact_array_length()):
        name = body.compact_string()
        partitions = []
        for _ in range(body.compact_array_length()):
            index = body.int32()
            records = body.compact_bytes()
            body.skip_tagged_fields()
            partitions.append(PartitionData(index, records))
        body.skip_tagged_fields()
        topics.append(TopicData(name, partitions))
    return topics
