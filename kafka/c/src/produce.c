// Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "broker.h"
#include "files.h"
#include "record_batches.h"

enum { NO_ERROR = 0, UNKNOWN_TOPIC_OR_PARTITION = 3 };

static pthread_mutex_t append_lock = PTHREAD_MUTEX_INITIALIZER;

// Appends the batches to the partition's log, numbered to follow on from
// what's already there, and returns the offset of the first new record.
static bool append(const char *log_directory, const Topic *topic, int32_t index, const uint8_t *records,
                   int32_t length, int64_t *base_offset) {
    char directory[4096], path[4200];
    snprintf(directory, sizeof directory, "%s/%s-%d", log_directory, topic->name, (int)index);
    snprintf(path, sizeof path, "%s/00000000000000000000.log", directory);

    pthread_mutex_lock(&append_lock);
    bool ok = make_directories(directory);
    uint8_t *existing;
    size_t existing_length;
    read_whole_file(path, &existing, &existing_length);
    *base_offset = record_batches_next_offset(existing, existing_length);
    free(existing);
    if (ok && records && length > 0) {
        uint8_t *copy = malloc((size_t)length);
        FILE *file = copy ? fopen(path, "ab") : NULL;
        if (file) {
            memcpy(copy, records, (size_t)length);
            record_batches_rebase(copy, (size_t)length, *base_offset);
            ok = fwrite(copy, 1, (size_t)length, file) == (size_t)length;
            ok = fclose(file) == 0 && ok;
        } else {
            ok = false;
        }
        free(copy);
    }
    pthread_mutex_unlock(&append_lock);
    if (!ok) perror(path);
    return ok;
}

static void write_partition_result(WireWriter *out, const char *log_directory, const Topic *topic, int32_t index,
                                   const uint8_t *records, int32_t length) {
    int64_t base_offset;
    bool exists = topic && topic_partition(topic, index);
    if (exists && append(log_directory, topic, index, records, length, &base_offset)) {
        ww_int32(out, index);
        ww_int16(out, NO_ERROR);
        ww_int64(out, base_offset);
        ww_int64(out, -1); // log_append_time_ms: -1 means the producer's own timestamps were kept
        ww_int64(out, 0); // log_start_offset: we never delete old records
    } else {
        ww_int32(out, index);
        ww_int16(out, UNKNOWN_TOPIC_OR_PARTITION);
        ww_int64(out, -1); // base_offset
        ww_int64(out, -1); // log_append_time_ms
        ww_int64(out, -1); // log_start_offset
    }
    ww_unsigned_varint(out, 1); // no per-record errors
    ww_compact_string(out, NULL, 0); // error_message
    ww_empty_tagged_fields(out);
}

typedef struct {
    int32_t index;
    const uint8_t *records; // points into the request
    int32_t length;         // -1 for null
} PartitionData;

typedef struct {
    const uint8_t *name;
    int32_t name_length;
    PartitionData *partitions;
    int32_t partition_count;
} TopicData;

static void free_topics(TopicData *topics, int32_t count) {
    for (int32_t t = 0; t < count; t++) free(topics[t].partitions);
    free(topics);
}

bool produce_respond(Request *request, const ClusterMetadata *metadata, const char *log_directory, WireWriter *out) {
    WireReader *body = &request->body;
    const uint8_t *ignored;
    wr_compact_string(body, &ignored); // transactional_id
    wr_int16(body); // acks
    wr_int32(body); // timeout_ms

    // Everything is parsed before anything is written, so a malformed request changes nothing.
    int32_t topic_count = wr_compact_array_length(body);
    if (topic_count < 0) topic_count = 0;
    TopicData *topics = calloc((size_t)topic_count + 1, sizeof(TopicData));
    if (!topics) return false;
    for (int32_t t = 0; t < topic_count && !body->failed; t++) {
        TopicData *topic = &topics[t];
        topic->name_length = wr_compact_string(body, &topic->name);
        int32_t partition_count = wr_compact_array_length(body);
        if (partition_count < 0) partition_count = 0;
        topic->partitions = calloc((size_t)partition_count + 1, sizeof(PartitionData));
        if (!topic->partitions) {
            body->failed = true;
            break;
        }
        topic->partition_count = partition_count;
        for (int32_t p = 0; p < partition_count && !body->failed; p++) {
            topic->partitions[p].index = wr_int32(body);
            topic->partitions[p].length = wr_compact_bytes(body, &topic->partitions[p].records);
            wr_skip_tagged_fields(body);
        }
        wr_skip_tagged_fields(body);
    }
    if (body->failed) {
        free_topics(topics, topic_count);
        return false;
    }

    ww_unsigned_varint(out, (uint32_t)topic_count + 1);
    for (int32_t t = 0; t < topic_count; t++) {
        const TopicData *data = &topics[t];
        size_t name_length = data->name_length > 0 ? (size_t)data->name_length : 0;
        const Topic *topic = data->name ? cluster_metadata_topic_named(metadata, data->name, name_length) : NULL;
        ww_compact_string(out, data->name ? (const char *)data->name : NULL, name_length);
        ww_unsigned_varint(out, (uint32_t)data->partition_count + 1);
        for (int32_t p = 0; p < data->partition_count; p++) {
            const PartitionData *partition = &data->partitions[p];
            write_partition_result(out, log_directory, topic, partition->index, partition->records, partition->length);
        }
        ww_empty_tagged_fields(out);
    }
    ww_int32(out, 0); // throttle_time_ms
    ww_empty_tagged_fields(out);
    free_topics(topics, topic_count);
    return true;
}
