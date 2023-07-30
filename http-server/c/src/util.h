/*
 * Small helpers the rest of the program leans on: allocation that can't fail,
 * and the ASCII and whitespace rules the Java version got from its String class.
 */
#ifndef HTTP_SERVER_UTIL_H
#define HTTP_SERVER_UTIL_H

#include <stdbool.h>
#include <stddef.h>

/* Allocation. These abort on out-of-memory. */

void *xmalloc(size_t size);
void *xrealloc(void *pointer, size_t size);
char *xstrndup(const char *text, size_t length);

/** Lower-cases ASCII letters in place. HTTP's case-insensitive parts are all ASCII. */
void ascii_lower(char *text);

bool ascii_equals_ignore_case(const char *a, const char *b);

/** A copy of text[0..length) without leading and trailing whitespace, like Java's String.strip(). */
char *strip_copy(const char *text, size_t length);

/**
 * Parses a whole string as a signed integer in the given base, like Java's
 * Long.parseLong: an optional sign, then at least one digit, and nothing else.
 * Returns false if it isn't one, or if it doesn't fit in [-max - 1, max].
 */
bool parse_integer(const char *text, int base, long long max, long long *value);

#endif
