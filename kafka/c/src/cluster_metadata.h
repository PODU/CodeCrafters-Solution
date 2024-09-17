#ifndef CLUSTER_METADATA_H
#define CLUSTER_METADATA_H

// What the cluster knows about its topics, read from the __cluster_metadata log.
// That log is a series of record batches, and each record's value is one
// metadata change: a topic was created, a partition was assigned, and so on.
// The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.

#include <stddef.h>
#include <stdint.h>

typedef struct {
    int32_t *items;
    size_t count;
} Int32List;

typedef struct {
    int32_t index;
    int32_t leader;
    int32_t leader_epoch;
    Int32List replicas;
    Int32List in_sync_replicas;
} Partition;

typedef struct {
    char *name;
    size_t name_length;
    uint8_t id[16];
    Partition *partitions;
    size_t partition_count;
} Topic;

typedef struct {
    Topic *topics;
    size_t topic_count;
} ClusterMetadata;

// Reads the metadata log under log_directory. A missing log just means a cluster with no topics yet.
ClusterMetadata cluster_metadata_load(const char *log_directory);
void cluster_metadata_free(ClusterMetadata *metadata);

const Topic *cluster_metadata_topic_named(const ClusterMetadata *metadata, const uint8_t *name, size_t length);
const Topic *cluster_metadata_topic_with_id(const ClusterMetadata *metadata, const uint8_t id[16]);
const Partition *topic_partition(const Topic *topic, int32_t index);

#endif
