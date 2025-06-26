"""Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).

A log file is just batches one after another, each starting with:

    baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
    crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
    maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
    recordCount int32, then the records.

batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
"""

import struct
from dataclasses import dataclass

from .wire import WireReader

BASE_OFFSET_AND_LENGTH = 12
LAST_OFFSET_DELTA_POSITION = 23
RECORD_COUNT_POSITION = 57
RECORDS_POSITION = 61


@dataclass(frozen=True)
class Record:
    key: bytes | None
    value: bytes | None


def _batches(log: bytes):
    """Yields (start, end) of each complete batch. A half-written batch at the end is ignored."""
    position = 0
    while position + BASE_OFFSET_AND_LENGTH <= len(log):
        (length,) = struct.unpack_from(">i", log, position + 8)
        end = position + BASE_OFFSET_AND_LENGTH + length
        if end > len(log) or end < position + RECORDS_POSITION:
            return
        yield position, end
        position = end


def records(log: bytes) -> list[Record]:
    found = []
    for start, end in _batches(log):
        (count,) = struct.unpack_from(">i", log, start + RECORD_COUNT_POSITION)
        reader = WireReader(log, start + RECORDS_POSITION, end)
        for _ in range(count):
            found.append(_read_record(reader))
    return found


def _read_record(reader: WireReader) -> Record:
    """A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints."""
    length = reader.varint()
    end = reader.position + length
    reader.int8()  # attributes
    reader.varint()  # timestamp delta
    reader.varint()  # offset delta
    key_length = reader.varint()
    key = None if key_length < 0 else reader.bytes(key_length)
    value_length = reader.varint()
    value = None if value_length < 0 else reader.bytes(value_length)
    reader.position = end  # skip the headers, which we don't need
    return Record(key, value)


def next_offset(log: bytes) -> int:
    """The offset the next appended record will get: one past the last record already in the log."""
    nxt = 0
    for start, _ in _batches(log):
        (base_offset,) = struct.unpack_from(">q", log, start)
        (last_offset_delta,) = struct.unpack_from(">i", log, start + LAST_OFFSET_DELTA_POSITION)
        nxt = base_offset + last_offset_delta + 1
    return nxt


def with_base_offset(batches: bytes, first_offset: int) -> bytes:
    """Copies the batches with their base offsets moved to start at first_offset.
    The CRC only covers bytes from the attributes onwards, so it stays valid."""
    copy = bytearray(batches)
    offset = first_offset
    for start, _ in _batches(copy):
        (last_offset_delta,) = struct.unpack_from(">i", copy, start + LAST_OFFSET_DELTA_POSITION)
        struct.pack_into(">q", copy, start, offset)
        offset += last_offset_delta + 1
    return bytes(copy)
