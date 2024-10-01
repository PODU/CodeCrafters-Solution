#include "record_batches.hpp"

namespace record_batches {
namespace {

constexpr std::size_t BASE_OFFSET_AND_LENGTH = 12;
constexpr std::size_t LAST_OFFSET_DELTA_POSITION = 23;
constexpr std::size_t RECORDS_POSITION = 61;

std::optional<Bytes> optional_bytes(WireReader &reader, std::int32_t length) {
    if (length < 0) return std::nullopt;
    auto bytes = reader.bytes(static_cast<std::size_t>(length));
    return Bytes(bytes.begin(), bytes.end());
}

// A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.
Record read_record(WireReader &reader) {
    std::int32_t length = reader.varint();
    if (length < 0) throw WireError("negative record length");
    std::size_t end = reader.position() + static_cast<std::size_t>(length);
    reader.int8();    // attributes
    reader.varlong(); // timestamp delta
    reader.varint();  // offset delta
    Record record;
    record.key = optional_bytes(reader, reader.varint());
    record.value = optional_bytes(reader, reader.varint());
    reader.position(end); // headers, which we don't need
    return record;
}

} // namespace

std::vector<Record> records(std::span<const std::uint8_t> log) {
    std::vector<Record> records;
    std::size_t position = 0;
    while (position + RECORDS_POSITION <= log.size()) {
        std::uint32_t batch_length = read_be32(log.data() + position + 8);
        if (batch_length < RECORDS_POSITION - BASE_OFFSET_AND_LENGTH ||
            batch_length > log.size() - position - BASE_OFFSET_AND_LENGTH) {
            break; // a half-written batch at the end of the file
        }
        std::size_t batch_end = position + BASE_OFFSET_AND_LENGTH + batch_length;
        auto record_count = static_cast<std::int32_t>(read_be32(log.data() + position + RECORDS_POSITION - 4));
        WireReader body(log.subspan(position + RECORDS_POSITION, batch_end - position - RECORDS_POSITION));
        for (std::int32_t i = 0; i < record_count; ++i) records.push_back(read_record(body));
        position = batch_end;
    }
    return records;
}

std::int64_t next_offset(std::span<const std::uint8_t> log) {
    std::int64_t next = 0;
    std::size_t position = 0;
    while (position + RECORDS_POSITION <= log.size()) {
        auto base_offset = static_cast<std::int64_t>(read_be64(log.data() + position));
        std::uint32_t batch_length = read_be32(log.data() + position + 8);
        auto last_offset_delta = static_cast<std::int32_t>(read_be32(log.data() + position + LAST_OFFSET_DELTA_POSITION));
        next = base_offset + last_offset_delta + 1;
        position += BASE_OFFSET_AND_LENGTH + batch_length;
    }
    return next;
}

Bytes with_base_offset(std::span<const std::uint8_t> batches, std::int64_t first_offset) {
    Bytes copy(batches.begin(), batches.end());
    std::int64_t offset = first_offset;
    std::size_t position = 0;
    while (position + RECORDS_POSITION <= copy.size()) {
        std::uint32_t batch_length = read_be32(copy.data() + position + 8);
        auto last_offset_delta = static_cast<std::int32_t>(read_be32(copy.data() + position + LAST_OFFSET_DELTA_POSITION));
        write_be64(copy.data() + position, static_cast<std::uint64_t>(offset));
        offset += last_offset_delta + 1;
        position += BASE_OFFSET_AND_LENGTH + batch_length;
    }
    return copy;
}

} // namespace record_batches
