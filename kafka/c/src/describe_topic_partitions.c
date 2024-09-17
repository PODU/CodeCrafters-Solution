// DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.

#include <stdlib.h>
#include <string.h>

#include "broker.h"

enum { NO_ERROR = 0, UNKNOWN_TOPIC_OR_PARTITION = 3 };

typedef struct {
    const uint8_t *bytes;
    size_t length;
} Name;

static int compare_names(const void *a, const void *b) {
    const Name *x = a, *y = b;
    size_t shorter = x->length < y->length ? x->length : y->length;
    int order = shorter ? memcmp(x->bytes, y->bytes, shorter) : 0;
    if (order != 0) return order;
    return (x->length > y->length) - (x->length < y->length);
}

static void write_topic(WireWriter *out, const Name *name, const Topic *topic) {
    static const uint8_t no_topic_id[16] = {0};
    ww_int16(out, topic ? NO_ERROR : UNKNOWN_TOPIC_OR_PARTITION);
    ww_compact_string(out, (const char *)name->bytes, name->length);
    ww_bytes(out, topic ? topic->id : no_topic_id, 16);
    ww_bool(out, false); // is_internal
    size_t partition_count = topic ? topic->partition_count : 0;
    ww_unsigned_varint(out, (uint32_t)partition_count + 1);
    for (size_t i = 0; i < partition_count; i++) {
        const Partition *partition = &topic->partitions[i];
        ww_int16(out, NO_ERROR);
        ww_int32(out, partition->index);
        ww_int32(out, partition->leader);
        ww_int32(out, partition->leader_epoch);
        ww_compact_int32_array(out, partition->replicas.items, partition->replicas.count);
        ww_compact_int32_array(out, partition->in_sync_replicas.items, partition->in_sync_replicas.count);
        ww_compact_int32_array(out, NULL, 0); // eligible leader replicas
        ww_compact_int32_array(out, NULL, 0); // last known eligible leader replicas
        ww_compact_int32_array(out, NULL, 0); // offline replicas
        ww_empty_tagged_fields(out);
    }
    ww_int32(out, 0); // topic_authorized_operations
    ww_empty_tagged_fields(out);
}

bool describe_topic_partitions_respond(Request *request, const ClusterMetadata *metadata, WireWriter *out) {
    WireReader *body = &request->body;
    int32_t count = wr_compact_array_length(body);
    if (count < 0) count = 0;
    Name *names = calloc((size_t)count + 1, sizeof(Name));
    if (!names) return false;
    for (int32_t i = 0; i < count; i++) {
        int32_t length = wr_compact_string(body, &names[i].bytes);
        names[i].length = length > 0 ? (size_t)length : 0;
        wr_skip_tagged_fields(body);
    }
    if (body->failed) {
        free(names);
        return false;
    }
    // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
    qsort(names, (size_t)count, sizeof(Name), compare_names); // the response lists topics alphabetically

    ww_int32(out, 0); // throttle_time_ms
    ww_unsigned_varint(out, (uint32_t)count + 1);
    for (int32_t i = 0; i < count; i++) {
        write_topic(out, &names[i], cluster_metadata_topic_named(metadata, names[i].bytes, names[i].length));
    }
    ww_int8(out, -1); // next_cursor: null, since there's no next page
    ww_empty_tagged_fields(out);
    free(names);
    return true;
}
