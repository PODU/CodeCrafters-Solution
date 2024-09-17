// ApiVersions (key 18): tells clients which APIs we support and in which versions.

#include "broker.h"

enum { UNSUPPORTED_VERSION = 35 };

static const struct {
    int16_t api_key, min_version, max_version;
} SUPPORTED[] = {
    {API_PRODUCE, 0, 11},
    {API_FETCH, 0, 16},
    {API_VERSIONS, 0, 4},
    {API_DESCRIBE_TOPIC_PARTITIONS, 0, 0},
};

// Response body, version 4. A client asking in a version we don't speak
// still gets the full list, alongside the error, so it can retry in one we do.
bool api_versions_respond(Request *request, WireWriter *out) {
    bool version_supported = request->api_version >= 0 && request->api_version <= 4;
    ww_int16(out, version_supported ? 0 : UNSUPPORTED_VERSION);
    size_t count = sizeof SUPPORTED / sizeof SUPPORTED[0];
    ww_unsigned_varint(out, (uint32_t)count + 1);
    for (size_t i = 0; i < count; i++) {
        ww_int16(out, SUPPORTED[i].api_key);
        ww_int16(out, SUPPORTED[i].min_version);
        ww_int16(out, SUPPORTED[i].max_version);
        ww_empty_tagged_fields(out);
    }
    ww_int32(out, 0); // throttle_time_ms
    ww_empty_tagged_fields(out);
    return true;
}
