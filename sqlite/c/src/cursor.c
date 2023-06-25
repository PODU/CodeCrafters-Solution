#include "cursor.h"

#include "util.h"

Cursor cursor_at(const unsigned char *data, size_t length, size_t position) {
    return (Cursor) { .data = data, .length = length, .position = position };
}

static void need(const Cursor *cursor, size_t bytes) {
    if (cursor->position > cursor->length || bytes > cursor->length - cursor->position) {
        fail("database disk image is malformed");
    }
}

unsigned cursor_u8(Cursor *cursor) {
    need(cursor, 1);
    return cursor->data[cursor->position++];
}

unsigned cursor_u16(Cursor *cursor) {
    unsigned high = cursor_u8(cursor);
    return high << 8 | cursor_u8(cursor);
}

uint32_t cursor_u32(Cursor *cursor) {
    uint32_t high = cursor_u16(cursor);
    return high << 16 | cursor_u16(cursor);
}

int64_t cursor_signed(Cursor *cursor, int bytes) {
    // The first byte keeps its sign. The shifts are done unsigned, where they're well defined.
    uint64_t value = (uint64_t) (int64_t) (int8_t) cursor_u8(cursor);
    for (int i = 1; i < bytes; i++) {
        value = value << 8 | cursor_u8(cursor);
    }
    return (int64_t) value;
}

int64_t cursor_varint(Cursor *cursor) {
    uint64_t value = 0;
    for (int i = 0; i < 8; i++) {
        unsigned b = cursor_u8(cursor);
        value = value << 7 | (b & 0x7F);
        if ((b & 0x80) == 0) {
            return (int64_t) value;
        }
    }
    return (int64_t) (value << 8 | cursor_u8(cursor));
}

const unsigned char *cursor_take(Cursor *cursor, size_t length) {
    need(cursor, length);
    const unsigned char *bytes = cursor->data + cursor->position;
    cursor->position += length;
    return bytes;
}
