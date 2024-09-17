#include "record_batches.h"

#include "wire.h"

enum {
    BASE_OFFSET_AND_LENGTH = 12,
    LAST_OFFSET_DELTA_POSITION = 23,
    RECORDS_POSITION = 61,
};

// A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.
static bool read_record(WireReader *reader, Record *record) {
    int32_t length = wr_varint(reader);
    if (reader->failed || length < 0 || (size_t)length > wr_remaining(reader)) return false;
    size_t end = reader->pos + (size_t)length;
    wr_int8(reader);    // attributes
    wr_varlong(reader); // timestamp delta
    wr_varint(reader);  // offset delta
    record->key_length = wr_varint(reader);
    record->key = NULL;
    if (record->key_length >= 0) wr_bytes(reader, (size_t)record->key_length, &record->key);
    record->value_length = wr_varint(reader);
    record->value = NULL;
    if (record->value_length >= 0) wr_bytes(reader, (size_t)record->value_length, &record->value);
    if (reader->failed || reader->pos > end) return false;
    reader->pos = end; // headers, which we don't need
    return true;
}

void record_batches_each_record(const uint8_t *log, size_t length, RecordVisitor visit, void *context) {
    size_t position = 0;
    while (position + RECORDS_POSITION <= length) {
        uint32_t batch_length = be32(log + position + 8);
        if (batch_length < RECORDS_POSITION - BASE_OFFSET_AND_LENGTH ||
            batch_length > length - position - BASE_OFFSET_AND_LENGTH) {
            break; // a half-written batch at the end of the file
        }
        size_t batch_end = position + BASE_OFFSET_AND_LENGTH + batch_length;
        int32_t record_count = (int32_t)be32(log + position + RECORDS_POSITION - 4);
        WireReader body = wire_reader(log + position + RECORDS_POSITION, batch_end - position - RECORDS_POSITION);
        for (int32_t i = 0; i < record_count; i++) {
            Record record;
            if (!read_record(&body, &record)) break;
            visit(&record, context);
        }
        position = batch_end;
    }
}

int64_t record_batches_next_offset(const uint8_t *log, size_t length) {
    int64_t next = 0;
    size_t position = 0;
    while (position + RECORDS_POSITION <= length) {
        int64_t base_offset = (int64_t)be64(log + position);
        uint32_t batch_length = be32(log + position + 8);
        int32_t last_offset_delta = (int32_t)be32(log + position + LAST_OFFSET_DELTA_POSITION);
        next = base_offset + last_offset_delta + 1;
        position += BASE_OFFSET_AND_LENGTH + (size_t)batch_length;
    }
    return next;
}

void record_batches_rebase(uint8_t *batches, size_t length, int64_t first_offset) {
    int64_t offset = first_offset;
    size_t position = 0;
    while (position + RECORDS_POSITION <= length) {
        uint32_t batch_length = be32(batches + position + 8);
        int32_t last_offset_delta = (int32_t)be32(batches + position + LAST_OFFSET_DELTA_POSITION);
        put_be64(batches + position, (uint64_t)offset);
        offset += last_offset_delta + 1;
        position += BASE_OFFSET_AND_LENGTH + (size_t)batch_length;
    }
}
