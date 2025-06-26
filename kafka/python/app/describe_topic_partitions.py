"""DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about."""

from .cluster_metadata import ClusterMetadata, Topic
from .wire import WireWriter

NO_ERROR = 0
UNKNOWN_TOPIC_OR_PARTITION = 3
NO_TOPIC_ID = bytes(16)


def respond(request, metadata: ClusterMetadata) -> bytes:
    body = request.body
    names = []
    for _ in range(body.compact_array_length()):
        names.append(body.compact_string())
        body.skip_tagged_fields()
    # The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
    names.sort()  # the response lists topics alphabetically

    response = WireWriter().int32(0)  # throttle_time_ms
    response.compact_array(names, lambda name: _write_topic(response, name, metadata.topic_named(name)))
    return (response
            .int8(-1)  # next_cursor: null, since there's no next page
            .empty_tagged_fields()
            .to_bytes())


def _write_topic(response: WireWriter, name: str, topic: Topic | None) -> None:
    (response.int16(UNKNOWN_TOPIC_OR_PARTITION if topic is None else NO_ERROR)
     .compact_string(name)
     .uuid(NO_TOPIC_ID if topic is None else topic.id)
     .bool(False))  # is_internal
    partitions = [] if topic is None else topic.partitions
    response.compact_array(partitions, lambda partition: response
                           .int16(NO_ERROR)
                           .int32(partition.index)
                           .int32(partition.leader)
                           .int32(partition.leader_epoch)
                           .compact_int32_array(partition.replicas)
                           .compact_int32_array(partition.in_sync_replicas)
                           .compact_int32_array([])  # eligible leader replicas
                           .compact_int32_array([])  # last known eligible leader replicas
                           .compact_int32_array([])  # offline replicas
                           .empty_tagged_fields())
    (response.int32(0)  # topic_authorized_operations
     .empty_tagged_fields())
