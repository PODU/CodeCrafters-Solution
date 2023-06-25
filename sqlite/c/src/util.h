/*
 * Small helpers the rest of the program leans on: allocation that can't fail,
 * a growable byte buffer, an arena for parsed SQL, ASCII text helpers, and
 * fail(), which stands in for the Java version's exceptions.
 */
#ifndef SQLITE_UTIL_H
#define SQLITE_UTIL_H

#include <stdbool.h>
#include <stddef.h>

/**
 * Prints "Error: ..." and exits with status 1, the way the Java version's
 * Main reports an exception. Anything already printed to stdout is flushed first.
 */
_Noreturn void fail(const char *format, ...);

/* Allocation. These abort on out-of-memory. */

void *xmalloc(size_t size);
void *xrealloc(void *pointer, size_t size);
char *xstrndup(const char *text, size_t length);

/**
 * Makes room for one more item in a growable array, doubling its capacity when it's full.
 * Use as: items = grow(items, count, &capacity, sizeof *items).
 */
void *grow(void *items, size_t count, size_t *capacity, size_t item_size);

/**
 * Every allocation made from an arena is freed at once by arena_free. A parsed
 * statement lives in one, so a parse that fails halfway leaks nothing.
 * A zeroed Arena is empty and ready to use.
 */
typedef struct {
    void **blocks;
    size_t count;
    size_t capacity;
} Arena;

void *arena_alloc(Arena *arena, size_t size);
char *arena_strndup(Arena *arena, const char *text, size_t length);

/** Like grow, for an array that lives in the arena. The old array stays allocated until arena_free. */
void *arena_grow(Arena *arena, void *items, size_t count, size_t *capacity, size_t item_size);

void arena_free(Arena *arena);

/** Bytes that can grow. A zeroed Buffer is empty and ready to use. */
typedef struct {
    unsigned char *data;
    size_t length;
    size_t capacity;
} Buffer;

void buffer_append(Buffer *buffer, const void *bytes, size_t length);
void buffer_append_byte(Buffer *buffer, unsigned char byte);
void buffer_append_string(Buffer *buffer, const char *text);
void buffer_free(Buffer *buffer);

/** SQL keywords and names are case-insensitive, but only for ASCII letters, as in SQLite. */
bool ascii_equals_ignore_case(const char *a, const char *b);

/** Does text contain part, ignoring the case of ASCII letters? */
bool ascii_contains_ignore_case(const char *text, const char *part);

bool starts_with(const char *text, const char *prefix);

#endif
