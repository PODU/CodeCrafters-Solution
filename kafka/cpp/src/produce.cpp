// Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.

#include <fstream>
#include <mutex>
#include <vector>

#include "apis.hpp"
#include "record_batches.hpp"

namespace produce {
namespace {

constexpr std::int16_t NO_ERROR = 0;
constexpr std::int16_t UNKNOWN_TOPIC_OR_PARTITION = 3;

std::mutex append_mutex;

struct PartitionData {
    std::int32_t index;
    std::optional<Bytes> records;
};

struct TopicData {
    std::string name;
    std::vector<PartitionData> partitions;
};

// Appends the batches to the partition's log, numbered to follow on from
// what's already there, and returns the offset of the first new record.
std::int64_t append(const std::filesystem::path &log_directory, const std::string &topic_name,
                    const PartitionData &partition) {
    std::lock_guard lock(append_mutex);
    auto directory = log_directory / (topic_name + "-" + std::to_string(partition.index));
    auto log = directory / "00000000000000000000.log";
    std::filesystem::create_directories(directory);
    std::int64_t base_offset = record_batches::next_offset(read_file(log));
    if (partition.records) {
        Bytes batches = record_batches::with_base_offset(*partition.records, base_offset);
        std::ofstream file(log, std::ios::binary | std::ios::app);
        file.write(reinterpret_cast<const char *>(batches.data()), static_cast<std::streamsize>(batches.size()));
        if (!file) throw std::runtime_error("couldn't write " + log.string());
    }
    return base_offset;
}

void write_partition_result(WireWriter &response, const Topic *topic, const std::string &topic_name,
                            const PartitionData &partition, const std::filesystem::path &log_directory) {
    bool exists = topic && topic->partition(partition.index);
    if (!exists) {
        response.int32(partition.index)
            .int16(UNKNOWN_TOPIC_OR_PARTITION)
            .int64(-1) // base_offset
            .int64(-1) // log_append_time_ms
            .int64(-1); // log_start_offset
    } else {
        std::int64_t base_offset = append(log_directory, topic_name, partition);
        response.int32(partition.index)
            .int16(NO_ERROR)
            .int64(base_offset)
            .int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
            .int64(0); // log_start_offset: we never delete old records
    }
    response.unsigned_varint(1) // no per-record errors
        .compact_string(std::nullopt) // error_message
        .empty_tagged_fields();
}

std::vector<TopicData> parse_topics(WireReader &body) {
    std::vector<TopicData> topics;
    std::int32_t topic_count = body.compact_array_length();
    for (std::int32_t t = 0; t < topic_count; ++t) {
        TopicData topic{body.compact_string().value_or(""), {}};
        std::int32_t partition_count = body.compact_array_length();
        for (std::int32_t p = 0; p < partition_count; ++p) {
            PartitionData partition{body.int32(), std::nullopt};
            if (auto records = body.compact_bytes_view()) partition.records = Bytes(records->begin(), records->end());
            body.skip_tagged_fields();
            topic.partitions.push_back(std::move(partition));
        }
        body.skip_tagged_fields();
        topics.push_back(std::move(topic));
    }
    return topics;
}

} // namespace

Bytes respond(Request &request, const ClusterMetadata &metadata, const std::filesystem::path &log_directory) {
    WireReader &body = request.body;
    body.compact_string(); // transactional_id
    body.int16(); // acks
    body.int32(); // timeout_ms
    std::vector<TopicData> topics = parse_topics(body);

    WireWriter response;
    response.compact_array(topics, [&](const TopicData &topic) {
        response.compact_string(topic.name);
        response.compact_array(topic.partitions, [&](const PartitionData &partition) {
            write_partition_result(response, metadata.topic_named(topic.name), topic.name, partition, log_directory);
        });
        response.empty_tagged_fields();
    });
    response.int32(0) // throttle_time_ms
        .empty_tagged_fields();
    return response.take();
}

} // namespace produce
