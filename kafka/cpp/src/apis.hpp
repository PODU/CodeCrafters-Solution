#pragma once

#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>

#include "cluster_metadata.hpp"
#include "wire.hpp"

constexpr std::int16_t API_PRODUCE = 0;
constexpr std::int16_t API_FETCH = 1;
constexpr std::int16_t API_VERSIONS = 18;
constexpr std::int16_t API_DESCRIBE_TOPIC_PARTITIONS = 75;

// Every request starts with this header (version 2), then the API's own body.
struct Request {
    std::int16_t api_key;
    std::int16_t api_version;
    std::int32_t correlation_id;
    std::optional<std::string> client_id;
    WireReader body;
};

// One function per API, each returning the response body.
namespace api_versions {
Bytes respond(const Request &request);
}

namespace describe_topic_partitions {
Bytes respond(Request &request, const ClusterMetadata &metadata);
}

namespace fetch {
Bytes respond(Request &request, const ClusterMetadata &metadata, const std::filesystem::path &log_directory);
}

namespace produce {
Bytes respond(Request &request, const ClusterMetadata &metadata, const std::filesystem::path &log_directory);
}
