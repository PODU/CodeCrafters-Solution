"""Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for."""

from dataclasses import dataclass
from pathlib import Path

from . import record_batches
from .cluster_metadata import LOG_FILE_NAME, ClusterMetadata, Topic
from .wire import WireReader, WireWriter

NO_ERROR = 0
UNKNOWN_TOPIC_ID = 100


@dataclass
class PartitionRequest:
    index: int
    fetch_offset: int


@dataclass
class TopicRequest:
    topic_id: bytes
    partitions: list[PartitionRequest]


def respond(request, metadata: ClusterMetadata, log_directory: Path) -> bytes:
    topics = _parse_topics(request.body)

    response = (WireWriter()
                .int32(0)  # throttle_time_ms
                .int16(NO_ERROR)
                .int32(0))  # session_id: we don't do fetch sessions
    response.unsigned_varint(len(topics) + 1)
    for topic_request in topics:
        topic = metadata.topic_with_id(topic_request.topic_id)
        response.uuid(topic_request.topic_id)
        response.unsigned_varint(len(topic_request.partitions) + 1)
        for partition in topic_request.partitions:
            _write_partition(response, topic, partition, log_directory)
        response.empty_tagged_fields()
    return response.empty_tagged_fields().to_bytes()


def _write_partition(response: WireWriter, topic: Topic | None, partition: PartitionRequest,
                     log_directory: Path) -> None:
    if topic is None:
        (response.int32(partition.index)
         .int16(UNKNOWN_TOPIC_ID)
         .int64(-1).int64(-1).int64(-1)  # high watermark, last stable offset, log start offset
         .unsigned_varint(1)  # no aborted transactions
         .int32(-1)  # preferred read replica
         .compact_bytes(b"")
         .empty_tagged_fields())
        return

    # The log on disk already holds whole record batches, in exactly the format
    # the response wants, so they're sent back byte for byte.
    log = log_directory / f"{topic.name}-{partition.index}" / LOG_FILE_NAME
    batches = log.read_bytes() if log.is_file() else b""
    high_watermark = record_batches.next_offset(batches)
    (response.int32(partition.index)
     .int16(NO_ERROR)
     .int64(high_watermark)
     .int64(high_watermark)  # last stable offset: no transactions here, so the same
     .int64(0)  # log start offset
     .unsigned_varint(1)  # no aborted transactions
     .int32(-1)  # preferred read replica: none, read from us
     .compact_bytes(batches)
     .empty_tagged_fields())


def _parse_topics(body: WireReader) -> list[TopicRequest]:
    body.int32()  # max_wait_ms
    body.int32()  # min_bytes
    body.int32()  # max_bytes
    body.int8()  # isolation_level
    body.int32()  # session_id
    body.int32()  # session_epoch

    topics = []
    for _ in range(body.compact_array_length()):
        topic_id = body.uuid()
        partitions = []
        for _ in range(body.compact_array_length()):
            index = body.int32()
            body.int32()  # current_leader_epoch
            fetch_offset = body.int64()
            body.int32()  # last_fetched_epoch
            body.int64()  # log_start_offset
            body.int32()  # partition_max_bytes
            body.skip_tagged_fields()
            partitions.append(PartitionRequest(index, fetch_offset))
        body.skip_tagged_fields()
        topics.append(TopicRequest(topic_id, partitions))
    # Forgotten topics and the rack ID follow. They don't affect what we send back.
    return topics
