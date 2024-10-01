#pragma once

// What the cluster knows about its topics, read from the __cluster_metadata log.
// That log is a series of record batches, and each record's value is one
// metadata change: a topic was created, a partition was assigned, and so on.
// The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.

#include <cstdint>
#include <filesystem>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "wire.hpp"

struct Partition {
    std::int32_t index;
    std::int32_t leader;
    std::int32_t leader_epoch;
    std::vector<std::int32_t> replicas;
    std::vector<std::int32_t> in_sync_replicas;
};

struct Topic {
    std::string name;
    Bytes id;
    std::vector<Partition> partitions;

    const Partition *partition(std::int32_t index) const;
};

class ClusterMetadata {
public:
    // A missing log just means a cluster with no topics yet.
    static ClusterMetadata load(const std::filesystem::path &log_directory);

    const Topic *topic_named(const std::string &name) const;
    const Topic *topic_with_id(const Bytes &id) const;

private:
    void read(const Bytes &log);
    void add_partition(const Bytes &value);

    std::map<std::string, std::shared_ptr<Topic>> topics_by_name_;
    std::map<Bytes, std::shared_ptr<Topic>> topics_by_id_;
};

// Reads a whole file. A missing file reads as empty.
Bytes read_file(const std::filesystem::path &path);
