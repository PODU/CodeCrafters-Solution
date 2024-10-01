// ApiVersions (key 18): tells clients which APIs we support and in which versions.

#include <array>

#include "apis.hpp"

namespace api_versions {
namespace {

constexpr std::int16_t UNSUPPORTED_VERSION = 35;

struct Supported {
    std::int16_t api_key, min_version, max_version;
};

constexpr std::array<Supported, 4> SUPPORTED{{
    {API_PRODUCE, 0, 11},
    {API_FETCH, 0, 16},
    {API_VERSIONS, 0, 4},
    {API_DESCRIBE_TOPIC_PARTITIONS, 0, 0},
}};

} // namespace

// Response body, version 4. A client asking in a version we don't speak
// still gets the full list, alongside the error, so it can retry in one we do.
Bytes respond(const Request &request) {
    bool version_supported = request.api_version >= 0 && request.api_version <= 4;
    WireWriter body;
    body.int16(version_supported ? 0 : UNSUPPORTED_VERSION);
    body.compact_array(SUPPORTED, [&](const Supported &api) {
        body.int16(api.api_key).int16(api.min_version).int16(api.max_version).empty_tagged_fields();
    });
    body.int32(0) // throttle_time_ms
        .empty_tagged_fields();
    return body.take();
}

} // namespace api_versions
