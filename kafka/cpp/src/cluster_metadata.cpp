#include "cluster_metadata.hpp"

#include <algorithm>
#include <fstream>
#include <iterator>

#include "record_batches.hpp"

namespace {

constexpr int TOPIC_RECORD = 2;
constexpr int PARTITION_RECORD = 3;

std::vector<std::int32_t> int32_array(WireReader &reader) {
    std::int32_t count = reader.compact_array_length();
    std::vector<std::int32_t> values;
    for (std::int32_t i = 0; i < count; ++i) values.push_back(reader.int32());
    return values;
}

} // namespace

Bytes read_file(const std::filesystem::path &path) {
    std::error_code error;
    if (!std::filesystem::is_regular_file(path, error)) return {};
    std::ifstream file(path, std::ios::binary);
    return Bytes(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
}

const Partition *Topic::partition(std::int32_t index) const {
    auto it = std::find_if(partitions.begin(), partitions.end(), [&](const Partition &p) { return p.index == index; });
    return it == partitions.end() ? nullptr : &*it;
}

ClusterMetadata ClusterMetadata::load(const std::filesystem::path &log_directory) {
    ClusterMetadata metadata;
    Bytes log = read_file(log_directory / "__cluster_metadata-0" / "00000000000000000000.log");
    if (!log.empty()) metadata.read(log);
    return metadata;
}

const Topic *ClusterMetadata::topic_named(const std::string &name) const {
    auto it = topics_by_name_.find(name);
    return it == topics_by_name_.end() ? nullptr : it->second.get();
}

const Topic *ClusterMetadata::topic_with_id(const Bytes &id) const {
    auto it = topics_by_id_.find(id);
    return it == topics_by_id_.end() ? nullptr : it->second.get();
}

void ClusterMetadata::read(const Bytes &log) {
    std::vector<Bytes> partition_records;
    for (auto &record : record_batches::records(log)) {
        if (!record.value || record.value->size() < 3) continue;
        WireReader value(*record.value);
        value.int8(); // frame version
        int type = value.int8();
        value.int8(); // record version
        if (type == TOPIC_RECORD) {
            auto topic = std::make_shared<Topic>();
            topic->name = value.compact_string().value_or("");
            topic->id = value.uuid();
            topics_by_name_[topic->name] = topic;
            topics_by_id_[topic->id] = topic;
        } else if (type == PARTITION_RECORD) {
            partition_records.push_back(std::move(*record.value));
        }
    }
    // Partitions name their topic by ID, so they're matched up once every topic is known.
    for (const auto &value : partition_records) add_partition(value);
    for (auto &[name, topic] : topics_by_name_) {
        std::sort(topic->partitions.begin(), topic->partitions.end(),
                  [](const Partition &a, const Partition &b) { return a.index < b.index; });
    }
}

void ClusterMetadata::add_partition(const Bytes &value) {
    WireReader reader(value);
    reader.int8(); // frame version
    reader.int8(); // type
    reader.int8(); // record version
    Partition partition;
    partition.index = reader.int32();
    Bytes topic_id = reader.uuid();
    partition.replicas = int32_array(reader);
    partition.in_sync_replicas = int32_array(reader);
    int32_array(reader); // replicas being removed
    int32_array(reader); // replicas being added
    partition.leader = reader.int32();
    partition.leader_epoch = reader.int32();

    auto it = topics_by_id_.find(topic_id);
    if (it != topics_by_id_.end()) it->second->partitions.push_back(std::move(partition));
}
