#include "wire.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

WireReader wire_reader(const uint8_t *data, size_t length) {
    return (WireReader){.data = data, .pos = 0, .end = length, .failed = false};
}

size_t wr_remaining(const WireReader *r) { return r->failed ? 0 : r->end - r->pos; }

bool wr_bytes(WireReader *r, size_t count, const uint8_t **out) {
    if (r->failed || count > r->end - r->pos) {
        r->failed = true;
        if (out) *out = NULL;
        return false;
    }
    if (out) *out = r->data + r->pos;
    r->pos += count;
    return true;
}

int8_t wr_int8(WireReader *r) {
    const uint8_t *p;
    return wr_bytes(r, 1, &p) ? (int8_t)p[0] : 0;
}

int16_t wr_int16(WireReader *r) {
    const uint8_t *p;
    return wr_bytes(r, 2, &p) ? (int16_t)be16(p) : 0;
}

int32_t wr_int32(WireReader *r) {
    const uint8_t *p;
    return wr_bytes(r, 4, &p) ? (int32_t)be32(p) : 0;
}

int64_t wr_int64(WireReader *r) {
    const uint8_t *p;
    return wr_bytes(r, 8, &p) ? (int64_t)be64(p) : 0;
}

// Seven bits per byte, low bits first. The top bit says another byte follows.
uint64_t wr_unsigned_varint(WireReader *r) {
    uint64_t value = 0;
    for (int shift = 0; shift < 64; shift += 7) {
        const uint8_t *p;
        if (!wr_bytes(r, 1, &p)) return 0;
        value |= (uint64_t)(p[0] & 0x7F) << shift;
        if ((p[0] & 0x80) == 0) return value;
    }
    r->failed = true; // longer than any 64-bit value
    return 0;
}

// Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2...
int32_t wr_varint(WireReader *r) {
    uint32_t raw = (uint32_t)wr_unsigned_varint(r);
    return (int32_t)(raw >> 1) ^ -(int32_t)(raw & 1);
}

int64_t wr_varlong(WireReader *r) {
    uint64_t raw = wr_unsigned_varint(r);
    return (int64_t)(raw >> 1) ^ -(int64_t)(raw & 1);
}

// The old-style string: an int16 length, -1 for null.
int32_t wr_nullable_string(WireReader *r, const uint8_t **out) {
    int16_t length = wr_int16(r);
    *out = NULL;
    if (length < 0) return -1;
    wr_bytes(r, (size_t)length, out);
    return length;
}

static int32_t compact_length(WireReader *r, const uint8_t **out) {
    uint64_t raw = wr_unsigned_varint(r);
    *out = NULL;
    if (raw == 0 || r->failed) return -1;
    if (raw - 1 > (uint64_t)wr_remaining(r)) {
        r->failed = true;
        return -1;
    }
    int32_t length = (int32_t)(raw - 1);
    wr_bytes(r, (size_t)length, out);
    return length;
}

int32_t wr_compact_string(WireReader *r, const uint8_t **out) { return compact_length(r, out); }

int32_t wr_compact_bytes(WireReader *r, const uint8_t **out) { return compact_length(r, out); }

int32_t wr_compact_array_length(WireReader *r) {
    uint64_t raw = wr_unsigned_varint(r);
    if (raw == 0 || r->failed) return -1;
    if (raw - 1 > (uint64_t)wr_remaining(r)) { // every element takes at least a byte
        r->failed = true;
        return -1;
    }
    return (int32_t)(raw - 1);
}

// Tagged fields are optional extras. We don't use any, so we just step over them.
void wr_skip_tagged_fields(WireReader *r) {
    uint64_t count = wr_unsigned_varint(r);
    for (uint64_t i = 0; i < count && !r->failed; i++) {
        wr_unsigned_varint(r); // tag
        uint64_t size = wr_unsigned_varint(r);
        if (size > wr_remaining(r)) {
            r->failed = true;
            return;
        }
        wr_bytes(r, (size_t)size, NULL);
    }
}

void ww_bytes(WireWriter *w, const void *bytes, size_t count) {
    if (count == 0) return;
    if (w->length + count > w->capacity) {
        size_t capacity = w->capacity ? w->capacity : 256;
        while (capacity < w->length + count) capacity *= 2;
        uint8_t *grown = realloc(w->data, capacity);
        if (!grown) {
            fprintf(stderr, "out of memory\n");
            abort();
        }
        w->data = grown;
        w->capacity = capacity;
    }
    memcpy(w->data + w->length, bytes, count);
    w->length += count;
}

void ww_int8(WireWriter *w, int8_t v) {
    uint8_t b = (uint8_t)v;
    ww_bytes(w, &b, 1);
}

void ww_bool(WireWriter *w, bool v) { ww_int8(w, v ? 1 : 0); }

void ww_int16(WireWriter *w, int16_t v) {
    uint8_t b[2] = {(uint8_t)((uint16_t)v >> 8), (uint8_t)v};
    ww_bytes(w, b, 2);
}

void ww_int32(WireWriter *w, int32_t v) {
    uint8_t b[4];
    put_be32(b, (uint32_t)v);
    ww_bytes(w, b, 4);
}

void ww_int64(WireWriter *w, int64_t v) {
    uint8_t b[8];
    put_be64(b, (uint64_t)v);
    ww_bytes(w, b, 8);
}

void ww_unsigned_varint(WireWriter *w, uint32_t v) {
    uint8_t b[5];
    size_t n = 0;
    while (v & ~0x7Fu) {
        b[n++] = (uint8_t)((v & 0x7F) | 0x80);
        v >>= 7;
    }
    b[n++] = (uint8_t)v;
    ww_bytes(w, b, n);
}

void ww_compact_string(WireWriter *w, const char *text, size_t length) {
    if (!text) {
        ww_unsigned_varint(w, 0);
        return;
    }
    ww_unsigned_varint(w, (uint32_t)length + 1);
    ww_bytes(w, text, length);
}

void ww_compact_bytes(WireWriter *w, const uint8_t *bytes, size_t length, bool is_null) {
    if (is_null) {
        ww_unsigned_varint(w, 0);
        return;
    }
    ww_unsigned_varint(w, (uint32_t)length + 1);
    ww_bytes(w, bytes, length);
}

void ww_compact_int32_array(WireWriter *w, const int32_t *items, size_t count) {
    ww_unsigned_varint(w, (uint32_t)count + 1);
    for (size_t i = 0; i < count; i++) ww_int32(w, items[i]);
}

void ww_empty_tagged_fields(WireWriter *w) { ww_unsigned_varint(w, 0); }

void ww_free(WireWriter *w) {
    free(w->data);
    *w = (WireWriter){0};
}
