#ifndef BROKER_H
#define BROKER_H

#include <stdbool.h>
#include <stdint.h>

#include "cluster_metadata.h"
#include "wire.h"

enum {
    API_PRODUCE = 0,
    API_FETCH = 1,
    API_VERSIONS = 18,
    API_DESCRIBE_TOPIC_PARTITIONS = 75,
};

// Every request starts with this header (version 2), then the API's own body.
typedef struct {
    int16_t api_key;
    int16_t api_version;
    int32_t correlation_id;
    WireReader body;
} Request;

// Listens on the port forever. Each connection gets its own thread, and
// requests on one connection are answered in order.
int broker_run(int port, const char *log_directory);

// One function per API. Each writes the response body to `out` and returns false
// if the request couldn't be parsed, in which case the connection is dropped.
bool api_versions_respond(Request *request, WireWriter *out);
bool describe_topic_partitions_respond(Request *request, const ClusterMetadata *metadata, WireWriter *out);
bool fetch_respond(Request *request, const ClusterMetadata *metadata, const char *log_directory, WireWriter *out);
bool produce_respond(Request *request, const ClusterMetadata *metadata, const char *log_directory, WireWriter *out);

#endif
