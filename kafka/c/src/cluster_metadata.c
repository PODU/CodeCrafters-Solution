#define _POSIX_C_SOURCE 200809L

#include "cluster_metadata.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "files.h"
#include "record_batches.h"
#include "wire.h"

enum { TOPIC_RECORD = 2, PARTITION_RECORD = 3 };

static void *checked_realloc(void *pointer, size_t size) {
    void *grown = realloc(pointer, size ? size : 1);
    if (!grown) {
        fprintf(stderr, "out of memory\n");
        abort();
    }
    return grown;
}

const Topic *cluster_metadata_topic_named(const ClusterMetadata *metadata, const uint8_t *name, size_t length) {
    for (size_t i = 0; i < metadata->topic_count; i++) {
        const Topic *topic = &metadata->topics[i];
        if (topic->name_length == length && memcmp(topic->name, name, length) == 0) return topic;
    }
    return NULL;
}

const Topic *cluster_metadata_topic_with_id(const ClusterMetadata *metadata, const uint8_t id[16]) {
    for (size_t i = 0; i < metadata->topic_count; i++) {
        if (memcmp(metadata->topics[i].id, id, 16) == 0) return &metadata->topics[i];
    }
    return NULL;
}

const Partition *topic_partition(const Topic *topic, int32_t index) {
    for (size_t i = 0; i < topic->partition_count; i++) {
        if (topic->partitions[i].index == index) return &topic->partitions[i];
    }
    return NULL;
}

static bool read_int32_list(WireReader *reader, Int32List *list) {
    int32_t count = wr_compact_array_length(reader);
    list->items = NULL;
    list->count = 0;
    if (count <= 0) return !reader->failed;
    list->items = checked_realloc(NULL, (size_t)count * sizeof(int32_t));
    for (int32_t i = 0; i < count; i++) list->items[i] = wr_int32(reader);
    list->count = (size_t)count;
    return !reader->failed;
}

static void add_topic(ClusterMetadata *metadata, WireReader *value) {
    const uint8_t *name;
    int32_t name_length = wr_compact_string(value, &name);
    const uint8_t *id;
    if (name_length < 0 || !wr_bytes(value, 16, &id)) return;

    // A later record for the same name replaces the earlier one, as a map would.
    Topic *topic = (Topic *)cluster_metadata_topic_named(metadata, name, (size_t)name_length);
    if (!topic) {
        metadata->topics = checked_realloc(metadata->topics, (metadata->topic_count + 1) * sizeof(Topic));
        topic = &metadata->topics[metadata->topic_count++];
        *topic = (Topic){0};
        topic->name = checked_realloc(NULL, (size_t)name_length + 1);
        memcpy(topic->name, name, (size_t)name_length);
        topic->name[name_length] = '\0';
        topic->name_length = (size_t)name_length;
    }
    memcpy(topic->id, id, 16);
}

static void add_partition(ClusterMetadata *metadata, WireReader *value) {
    Partition partition = {0};
    partition.index = wr_int32(value);
    const uint8_t *topic_id;
    if (!wr_bytes(value, 16, &topic_id)) return;
    Int32List removing = {0}, adding = {0};
    bool ok = read_int32_list(value, &partition.replicas) && read_int32_list(value, &partition.in_sync_replicas) &&
              read_int32_list(value, &removing) && read_int32_list(value, &adding);
    free(removing.items);
    free(adding.items);
    partition.leader = wr_int32(value);
    partition.leader_epoch = wr_int32(value);

    Topic *topic = (Topic *)cluster_metadata_topic_with_id(metadata, topic_id);
    if (!ok || value->failed || !topic) {
        free(partition.replicas.items);
        free(partition.in_sync_replicas.items);
        return;
    }
    topic->partitions = checked_realloc(topic->partitions, (topic->partition_count + 1) * sizeof(Partition));
    topic->partitions[topic->partition_count++] = partition;
}

typedef struct {
    ClusterMetadata *metadata;
    int pass; // topics first, then partitions, since partitions name their topic by ID
} LoadContext;

static void visit_record(const Record *record, void *context) {
    LoadContext *load = context;
    if (!record->value || record->value_length < 3) return;
    WireReader value = wire_reader(record->value, (size_t)record->value_length);
    wr_int8(&value); // frame version
    int8_t type = wr_int8(&value);
    wr_int8(&value); // record version
    if (load->pass == 0 && type == TOPIC_RECORD) add_topic(load->metadata, &value);
    if (load->pass == 1 && type == PARTITION_RECORD) add_partition(load->metadata, &value);
}

static int compare_partitions(const void *a, const void *b) {
    int32_t x = ((const Partition *)a)->index, y = ((const Partition *)b)->index;
    return (x > y) - (x < y);
}

ClusterMetadata cluster_metadata_load(const char *log_directory) {
    ClusterMetadata metadata = {0};
    char path[4096];
    snprintf(path, sizeof path, "%s/__cluster_metadata-0/00000000000000000000.log", log_directory);
    uint8_t *log;
    size_t length;
    if (!read_whole_file(path, &log, &length)) return metadata;

    for (int pass = 0; pass < 2; pass++) {
        LoadContext context = {&metadata, pass};
        record_batches_each_record(log, length, visit_record, &context);
    }
    free(log);
    for (size_t i = 0; i < metadata.topic_count; i++) {
        Topic *topic = &metadata.topics[i];
        if (topic->partition_count > 1) {
            qsort(topic->partitions, topic->partition_count, sizeof(Partition), compare_partitions);
        }
    }
    return metadata;
}

void cluster_metadata_free(ClusterMetadata *metadata) {
    for (size_t i = 0; i < metadata->topic_count; i++) {
        Topic *topic = &metadata->topics[i];
        for (size_t j = 0; j < topic->partition_count; j++) {
            free(topic->partitions[j].replicas.items);
            free(topic->partitions[j].in_sync_replicas.items);
        }
        free(topic->partitions);
        free(topic->name);
    }
    free(metadata->topics);
    *metadata = (ClusterMetadata){0};
}
