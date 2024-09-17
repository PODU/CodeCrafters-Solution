// Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.

#include <stdio.h>
#include <stdlib.h>

#include "broker.h"
#include "files.h"
#include "record_batches.h"

enum { NO_ERROR = 0, UNKNOWN_TOPIC_ID = 100 };

static void write_partition(WireWriter *out, const Topic *topic, int32_t index, const char *log_directory) {
    if (!topic) {
        ww_int32(out, index);
        ww_int16(out, UNKNOWN_TOPIC_ID);
        ww_int64(out, -1); // high watermark
        ww_int64(out, -1); // last stable offset
        ww_int64(out, -1); // log start offset
        ww_unsigned_varint(out, 1); // no aborted transactions
        ww_int32(out, -1); // preferred read replica
        ww_compact_bytes(out, NULL, 0, false);
        ww_empty_tagged_fields(out);
        return;
    }

    // The log on disk already holds whole record batches, in exactly the format
    // the response wants, so they're sent back byte for byte.
    char path[4096];
    snprintf(path, sizeof path, "%s/%s-%d/00000000000000000000.log", log_directory, topic->name, (int)index);
    uint8_t *records;
    size_t length;
    read_whole_file(path, &records, &length); // a missing log reads as empty
    int64_t high_watermark = record_batches_next_offset(records, length);
    ww_int32(out, index);
    ww_int16(out, NO_ERROR);
    ww_int64(out, high_watermark);
    ww_int64(out, high_watermark); // last stable offset: no transactions here, so the same
    ww_int64(out, 0); // log start offset
    ww_unsigned_varint(out, 1); // no aborted transactions
    ww_int32(out, -1); // preferred read replica: none, read from us
    ww_compact_bytes(out, records, length, false);
    ww_empty_tagged_fields(out);
    free(records);
}

bool fetch_respond(Request *request, const ClusterMetadata *metadata, const char *log_directory, WireWriter *out) {
    WireReader *body = &request->body;
    wr_int32(body); // max_wait_ms
    wr_int32(body); // min_bytes
    wr_int32(body); // max_bytes
    wr_int8(body); // isolation_level
    wr_int32(body); // session_id
    wr_int32(body); // session_epoch

    // The response mirrors the request's topics, so it's written as they're read.
    // Forgotten topics and the rack ID follow them. They don't affect what we send back.
    WireWriter topics = {0};
    int32_t topic_count = wr_compact_array_length(body);
    if (topic_count < 0) topic_count = 0;
    for (int32_t t = 0; t < topic_count && !body->failed; t++) {
        const uint8_t *topic_id;
        if (!wr_bytes(body, 16, &topic_id)) break;
        const Topic *topic = cluster_metadata_topic_with_id(metadata, topic_id);
        ww_bytes(&topics, topic_id, 16);
        int32_t partition_count = wr_compact_array_length(body);
        if (partition_count < 0) partition_count = 0;
        ww_unsigned_varint(&topics, (uint32_t)partition_count + 1);
        for (int32_t p = 0; p < partition_count && !body->failed; p++) {
            int32_t index = wr_int32(body);
            wr_int32(body); // current_leader_epoch
            wr_int64(body); // fetch_offset: we always send the whole log
            wr_int32(body); // last_fetched_epoch
            wr_int64(body); // log_start_offset
            wr_int32(body); // partition_max_bytes
            wr_skip_tagged_fields(body);
            if (!body->failed) write_partition(&topics, topic, index, log_directory);
        }
        wr_skip_tagged_fields(body);
        ww_empty_tagged_fields(&topics);
    }
    if (body->failed) {
        ww_free(&topics);
        return false;
    }

    ww_int32(out, 0); // throttle_time_ms
    ww_int16(out, NO_ERROR);
    ww_int32(out, 0); // session_id: we don't do fetch sessions
    ww_unsigned_varint(out, (uint32_t)topic_count + 1);
    ww_bytes(out, topics.data, topics.length);
    ww_empty_tagged_fields(out);
    ww_free(&topics);
    return true;
}
