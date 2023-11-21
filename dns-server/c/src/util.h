/*
 * Small helpers the rest of the program leans on: allocation that can't fail,
 * a growable byte buffer, and Java-style integer parsing.
 */
#ifndef DNS_SERVER_UTIL_H
#define DNS_SERVER_UTIL_H

#include <stdbool.h>
#include <stddef.h>

/* Allocation. These abort on out-of-memory. */

void *xmalloc(size_t size);
void *xrealloc(void *pointer, size_t size);

/**
 * Makes room for one more item in a growable array, doubling its capacity when it's full.
 * Use as: items = grow(items, count, &capacity, sizeof *items).
 */
void *grow(void *items, size_t count, size_t *capacity, size_t item_size);

/**
 * Bytes that can grow. Names and record data are kept as bytes rather than C
 * strings, since a label is allowed to contain any byte, zero included.
 * A zeroed Buffer is empty and ready to use.
 */
typedef struct {
    unsigned char *data;
    size_t length;
    size_t capacity;
} Buffer;

void buffer_append(Buffer *buffer, const void *bytes, size_t length);
void buffer_append_byte(Buffer *buffer, unsigned char byte);
void buffer_append_u16(Buffer *buffer, unsigned value);
Buffer buffer_copy(const Buffer *buffer);
void buffer_free(Buffer *buffer);

/**
 * Parses a whole string as a decimal int, like Java's Integer.parseInt: an
 * optional sign, then at least one digit, and nothing else. Returns false if
 * it isn't one, or if it doesn't fit in an int.
 */
bool parse_int(const char *text, int *value);

#endif
