#ifndef WIRE_H
#define WIRE_H

// Kafka's primitive types. Everything is big-endian. "Compact" types belong to
// the newer flexible versions: their lengths are unsigned varints holding
// length + 1, so 0 can mean null.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

static inline uint16_t be16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }

static inline uint32_t be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline uint64_t be64(const uint8_t *p) { return ((uint64_t)be32(p) << 32) | be32(p + 4); }

static inline void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static inline void put_be64(uint8_t *p, uint64_t v) {
    put_be32(p, (uint32_t)(v >> 32));
    put_be32(p + 4, (uint32_t)v);
}

// Reads from a byte range without copying. Running off the end sets `failed`,
// after which every read returns zero, so callers can check once at the end.
typedef struct {
    const uint8_t *data;
    size_t pos;
    size_t end;
    bool failed;
} WireReader;

WireReader wire_reader(const uint8_t *data, size_t length);
size_t wr_remaining(const WireReader *r);
// Points *out at the next `count` bytes and steps over them.
bool wr_bytes(WireReader *r, size_t count, const uint8_t **out);
int8_t wr_int8(WireReader *r);
int16_t wr_int16(WireReader *r);
int32_t wr_int32(WireReader *r);
int64_t wr_int64(WireReader *r);
uint64_t wr_unsigned_varint(WireReader *r);
int32_t wr_varint(WireReader *r);
int64_t wr_varlong(WireReader *r);
// String readers return the length, or -1 for null, and point *out at the bytes.
int32_t wr_nullable_string(WireReader *r, const uint8_t **out);
int32_t wr_compact_string(WireReader *r, const uint8_t **out);
int32_t wr_compact_bytes(WireReader *r, const uint8_t **out);
// Number of elements in a compact array, or -1 for a null one. Fails the reader
// if the count couldn't possibly fit in what's left, which guards allocations.
int32_t wr_compact_array_length(WireReader *r);
void wr_skip_tagged_fields(WireReader *r);

// A growable output buffer. Allocation failure aborts the program.
typedef struct {
    uint8_t *data;
    size_t length;
    size_t capacity;
} WireWriter;

void ww_bytes(WireWriter *w, const void *bytes, size_t count);
void ww_int8(WireWriter *w, int8_t v);
void ww_bool(WireWriter *w, bool v);
void ww_int16(WireWriter *w, int16_t v);
void ww_int32(WireWriter *w, int32_t v);
void ww_int64(WireWriter *w, int64_t v);
void ww_unsigned_varint(WireWriter *w, uint32_t v);
// A null `text` writes a null compact string.
void ww_compact_string(WireWriter *w, const char *text, size_t length);
// COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1.
void ww_compact_bytes(WireWriter *w, const uint8_t *bytes, size_t length, bool is_null);
void ww_compact_int32_array(WireWriter *w, const int32_t *items, size_t count);
// An empty set of tagged fields, which ends every flexible-version structure.
void ww_empty_tagged_fields(WireWriter *w);
void ww_free(WireWriter *w);

#endif
