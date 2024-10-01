// Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.

#include <vector>

#include "apis.hpp"
#include "record_batches.hpp"

namespace fetch {
namespace {

constexpr std::int16_t NO_ERROR = 0;
constexpr std::int16_t UNKNOWN_TOPIC_ID = 100;

struct PartitionRequest {
    std::int32_t index;
    std::int64_t fetch_offset;
};

struct TopicRequest {
    Bytes topic_id;
    std::vector<PartitionRequest> partitions;
};

void write_partition(WireWriter &response, const Topic *topic, const PartitionRequest &partition,
                     const std::filesystem::path &log_directory) {
    if (!topic) {
        response.int32(partition.index)
            .int16(UNKNOWN_TOPIC_ID)
            .int64(-1).int64(-1).int64(-1) // high watermark, last stable offset, log start offset
            .unsigned_varint(1) // no aborted transactions
            .int32(-1) // preferred read replica
            .compact_bytes(std::span<const std::uint8_t>{})
            .empty_tagged_fields();
        return;
    }

    // The log on disk already holds whole record batches, in exactly the format
    // the response wants, so they're sent back byte for byte.
    Bytes records = read_file(log_directory / (topic->name + "-" + std::to_string(partition.index)) /
                              "00000000000000000000.log");
    std::int64_t high_watermark = record_batches::next_offset(records);
    response.int32(partition.index)
        .int16(NO_ERROR)
        .int64(high_watermark)
        .int64(high_watermark) // last stable offset: no transactions here, so the same
        .int64(0) // log start offset
        .unsigned_varint(1) // no aborted transactions
        .int32(-1) // preferred read replica: none, read from us
        .compact_bytes(std::span<const std::uint8_t>(records))
        .empty_tagged_fields();
}

std::vector<TopicRequest> parse_topics(WireReader &body) {
    body.int32(); // max_wait_ms
    body.int32(); // min_bytes
    body.int32(); // max_bytes
    body.int8(); // isolation_level
    body.int32(); // session_id
    body.int32(); // session_epoch

    std::vector<TopicRequest> topics;
    std::int32_t topic_count = body.compact_array_length();
    for (std::int32_t t = 0; t < topic_count; ++t) {
        TopicRequest topic{body.uuid(), {}};
        std::int32_t partition_count = body.compact_array_length();
        for (std::int32_t p = 0; p < partition_count; ++p) {
            std::int32_t index = body.int32();
            body.int32(); // current_leader_epoch
            std::int64_t fetch_offset = body.int64();
            body.int32(); // last_fetched_epoch
            body.int64(); // log_start_offset
            body.int32(); // partition_max_bytes
            body.skip_tagged_fields();
            topic.partitions.push_back({index, fetch_offset});
        }
        body.skip_tagged_fields();
        topics.push_back(std::move(topic));
    }
    // Forgotten topics and the rack ID follow. They don't affect what we send back.
    return topics;
}

} // namespace

Bytes respond(Request &request, const ClusterMetadata &metadata, const std::filesystem::path &log_directory) {
    std::vector<TopicRequest> topics = parse_topics(request.body);

    WireWriter response;
    response.int32(0) // throttle_time_ms
        .int16(NO_ERROR)
        .int32(0); // session_id: we don't do fetch sessions
    response.compact_array(topics, [&](const TopicRequest &topic_request) {
        const Topic *topic = metadata.topic_with_id(topic_request.topic_id);
        response.uuid(topic_request.topic_id);
        response.compact_array(topic_request.partitions, [&](const PartitionRequest &partition) {
            write_partition(response, topic, partition, log_directory);
        });
        response.empty_tagged_fields();
    });
    response.empty_tagged_fields();
    return response.take();
}

} // namespace fetch
