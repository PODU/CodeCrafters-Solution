"""What the cluster knows about its topics, read from the __cluster_metadata log.

That log is a series of record batches, and each record's value is one
metadata change: a topic was created, a partition was assigned, and so on.
The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
"""

from dataclasses import dataclass, field
from pathlib import Path

from . import record_batches
from .wire import WireReader

TOPIC_RECORD = 2
PARTITION_RECORD = 3
LOG_FILE_NAME = "00000000000000000000.log"


@dataclass
class Partition:
    index: int
    leader: int
    leader_epoch: int
    replicas: list[int]
    in_sync_replicas: list[int]


@dataclass
class Topic:
    name: str
    id: bytes
    partitions: list[Partition] = field(default_factory=list)

    def partition(self, index: int) -> Partition | None:
        return next((p for p in self.partitions if p.index == index), None)


class ClusterMetadata:
    def __init__(self):
        self._by_name: dict[str, Topic] = {}
        self._by_id: dict[bytes, Topic] = {}

    @classmethod
    def load(cls, log_directory: Path) -> "ClusterMetadata":
        """Reads the log afresh. A missing log just means a cluster with no topics yet."""
        metadata = cls()
        log = log_directory / "__cluster_metadata-0" / LOG_FILE_NAME
        if log.is_file():
            metadata._read(log.read_bytes())
        return metadata

    def topic_named(self, name: str) -> Topic | None:
        return self._by_name.get(name)

    def topic_with_id(self, topic_id: bytes) -> Topic | None:
        return self._by_id.get(topic_id)

    def _read(self, log: bytes) -> None:
        partition_values = []
        for record in record_batches.records(log):
            if record.value is None or len(record.value) < 3:
                continue
            reader = WireReader(record.value)
            reader.int8()  # frame version
            record_type = reader.int8()
            reader.int8()  # record version
            if record_type == TOPIC_RECORD:
                name = reader.compact_string()
                topic = Topic(name, reader.uuid())
                self._by_name[name] = topic
                self._by_id[topic.id] = topic
            elif record_type == PARTITION_RECORD:
                partition_values.append(record.value)
        # Partitions name their topic by ID, so they're matched up once every topic is known.
        for value in partition_values:
            self._add_partition(value)
        for topic in self._by_name.values():
            topic.partitions.sort(key=lambda p: p.index)

    def _add_partition(self, value: bytes) -> None:
        reader = WireReader(value)
        reader.int8()  # frame version
        reader.int8()  # type
        reader.int8()  # record version
        index = reader.int32()
        topic_id = reader.uuid()
        replicas = _int32_array(reader)
        in_sync_replicas = _int32_array(reader)
        _int32_array(reader)  # replicas being removed
        _int32_array(reader)  # replicas being added
        leader = reader.int32()
        leader_epoch = reader.int32()

        topic = self.topic_with_id(topic_id)
        if topic is not None:
            topic.partitions.append(Partition(index, leader, leader_epoch, replicas, in_sync_replicas))


def _int32_array(reader: WireReader) -> list[int]:
    return [reader.int32() for _ in range(max(reader.compact_array_length(), 0))]
