// DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.

#include <algorithm>
#include <array>
#include <vector>

#include "apis.hpp"

namespace describe_topic_partitions {
namespace {

constexpr std::int16_t NO_ERROR = 0;
constexpr std::int16_t UNKNOWN_TOPIC_OR_PARTITION = 3;
constexpr std::array<std::uint8_t, 16> NO_TOPIC_ID{};

void write_topic(WireWriter &response, const std::string &name, const Topic *topic) {
    static const std::vector<Partition> no_partitions;
    response.int16(topic ? NO_ERROR : UNKNOWN_TOPIC_OR_PARTITION)
        .compact_string(name)
        .uuid(topic ? std::span<const std::uint8_t>(topic->id) : std::span<const std::uint8_t>(NO_TOPIC_ID))
        .boolean(false); // is_internal
    response.compact_array(topic ? topic->partitions : no_partitions, [&](const Partition &partition) {
        response.int16(NO_ERROR)
            .int32(partition.index)
            .int32(partition.leader)
            .int32(partition.leader_epoch)
            .compact_int32_array(partition.replicas)
            .compact_int32_array(partition.in_sync_replicas)
            .compact_int32_array({}) // eligible leader replicas
            .compact_int32_array({}) // last known eligible leader replicas
            .compact_int32_array({}) // offline replicas
            .empty_tagged_fields();
    });
    response.int32(0) // topic_authorized_operations
        .empty_tagged_fields();
}

} // namespace

Bytes respond(Request &request, const ClusterMetadata &metadata) {
    WireReader &body = request.body;
    std::vector<std::string> names;
    std::int32_t count = body.compact_array_length();
    for (std::int32_t i = 0; i < count; ++i) {
        names.push_back(body.compact_string().value_or(""));
        body.skip_tagged_fields();
    }
    // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
    std::sort(names.begin(), names.end()); // the response lists topics alphabetically

    WireWriter response;
    response.int32(0); // throttle_time_ms
    response.compact_array(names, [&](const std::string &name) { write_topic(response, name, metadata.topic_named(name)); });
    response.int8(-1) // next_cursor: null, since there's no next page
        .empty_tagged_fields();
    return response.take();
}

} // namespace describe_topic_partitions
