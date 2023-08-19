/*
 * Small helpers the rest of the program leans on: allocation that can't fail,
 * a growable byte buffer, hex, Java-style number parsing, and error messages.
 */
#ifndef BITTORRENT_UTIL_H
#define BITTORRENT_UTIL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Allocation. These abort on out-of-memory. */

void *xmalloc(size_t size);
void *xcalloc(size_t count, size_t size);
void *xrealloc(void *pointer, size_t size);
char *xstrdup(const char *text);
char *xstrndup(const char *text, size_t length);

/** Bytes that can grow. A zeroed Buffer is empty and ready to use. */
typedef struct {
    unsigned char *data;
    size_t length;
    size_t capacity;
} Buffer;

void buffer_append(Buffer *buffer, const void *bytes, size_t length);
void buffer_append_byte(Buffer *buffer, unsigned char byte);
void buffer_append_u32(Buffer *buffer, uint32_t value); /* big-endian, as the wire wants */
void buffer_append_text(Buffer *buffer, const char *text);
void buffer_printf(Buffer *buffer, const char *format, ...);
void buffer_free(Buffer *buffer);

uint32_t read_u32(const unsigned char *bytes); /* big-endian */

/** Lowercase hex. `out` needs room for 2 * length + 1 characters. */
void hex_encode(const unsigned char *bytes, size_t length, char *out);

/**
 * Parse a whole string of `length` bytes as a decimal number, like Java's
 * Long.parseLong / Integer.parseInt: an optional sign, at least one digit,
 * and nothing else. Return false if it isn't one, or if it doesn't fit.
 */
bool parse_long(const char *text, size_t length, long long *value);
bool parse_int(const char *text, int *value);

/*
 * Functions that can fail return false or NULL and leave a message here,
 * playing the part of the Java version's exceptions. The message is per
 * thread, so download workers don't trample each other's.
 */
void set_error(const char *format, ...);
const char *last_error(void);

#endif
