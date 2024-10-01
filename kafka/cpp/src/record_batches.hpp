#pragma once

// Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
// A log file is just batches one after another, each starting with:
//
//   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
//   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
//   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
//   recordCount int32, then the records.
//
// batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.

#include <cstdint>
#include <optional>
#include <span>
#include <vector>

#include "wire.hpp"

namespace record_batches {

struct Record {
    std::optional<Bytes> key;
    std::optional<Bytes> value;
};

// Every record in every batch of a log.
std::vector<Record> records(std::span<const std::uint8_t> log);

// The offset the next appended record will get: one past the last record already in the log.
std::int64_t next_offset(std::span<const std::uint8_t> log);

// Copies the batches with their base offsets moved to start at first_offset.
// The CRC only covers bytes from the attributes onwards, so it stays valid.
Bytes with_base_offset(std::span<const std::uint8_t> batches, std::int64_t first_offset);

} // namespace record_batches
