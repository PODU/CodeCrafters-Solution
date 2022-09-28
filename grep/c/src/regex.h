#ifndef GREP_REGEX_H
#define GREP_REGEX_H

#include <stddef.h>
#include <stdint.h>

/*
 * A small backtracking regex engine. It understands literals, ., \d, \w, \s
 * (and \D, \W, \S), [classes], ^ and $, groups with |, the quantifiers
 * * + ? {n} {n,} {n,m}, and backreferences \1 to \9.
 *
 * Patterns and text are arrays of Unicode code points (see utf8_decode).
 */
typedef struct Regex Regex;

/* Compiles a pattern. On failure returns NULL and points *error at a message. */
Regex *regex_compile(const uint32_t *pattern, size_t length, const char **error);

void regex_free(Regex *regex);

/*
 * Finds the leftmost match starting at or after from. Returns 1 and fills
 * *start and *end if there is one, 0 otherwise.
 */
int regex_find(const Regex *regex, const uint32_t *text, size_t length, size_t from,
               size_t *start, size_t *end);

/*
 * Decodes n bytes of UTF-8 into out (room for n code points) and returns how
 * many code points there were. offsets, if not NULL, needs room for n + 1
 * entries and gets each code point's byte offset, plus n at the end. A byte
 * that isn't valid UTF-8 becomes a code point of its own above U+10FFFF, so
 * it can still be matched by . and printed back unchanged.
 */
size_t utf8_decode(const unsigned char *bytes, size_t n, uint32_t *out, size_t *offsets);

#endif
