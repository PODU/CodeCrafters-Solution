/*
 * Reads big-endian numbers and SQLite varints out of a byte array, moving
 * forward as it goes.
 */
#ifndef SQLITE_CURSOR_H
#define SQLITE_CURSOR_H

#include <stddef.h>
#include <stdint.h>

/** Reading past data[length) is an error: the file is corrupt. */
typedef struct {
    const unsigned char *data;
    size_t length;
    size_t position;
} Cursor;

Cursor cursor_at(const unsigned char *data, size_t length, size_t position);

unsigned cursor_u8(Cursor *cursor);
unsigned cursor_u16(Cursor *cursor);
uint32_t cursor_u32(Cursor *cursor);

/** A signed big-endian integer of 1 to 8 bytes, as used in records. */
int64_t cursor_signed(Cursor *cursor, int bytes);

/**
 * A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
 * uses its high bit to say "more follows". A ninth byte, if there is one,
 * gives all 8 of its bits.
 */
int64_t cursor_varint(Cursor *cursor);

/** Points at the next length bytes and moves past them. */
const unsigned char *cursor_take(Cursor *cursor, size_t length);

#endif
