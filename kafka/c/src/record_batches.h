#ifndef RECORD_BATCHES_H
#define RECORD_BATCHES_H

// Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
// A log file is just batches one after another, each starting with:
//
//   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
//   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
//   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
//   recordCount int32, then the records.
//
// batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.

#include <stddef.h>
#include <stdint.h>

// A record's key and value point into the log they came from. A length of -1 means null.
typedef struct {
    const uint8_t *key;
    int32_t key_length;
    const uint8_t *value;
    int32_t value_length;
} Record;

typedef void (*RecordVisitor)(const Record *record, void *context);

// Calls `visit` for every record in every batch of a log.
void record_batches_each_record(const uint8_t *log, size_t length, RecordVisitor visit, void *context);

// The offset the next appended record will get: one past the last record already in the log.
int64_t record_batches_next_offset(const uint8_t *log, size_t length);

// Moves the batches' base offsets, in place, to start at first_offset.
// The CRC only covers bytes from the attributes onwards, so it stays valid.
void record_batches_rebase(uint8_t *batches, size_t length, int64_t first_offset);

#endif
