/*
 * Small helpers the rest of the program leans on: allocation that can't fail,
 * a growable string buffer, the whitespace rules of Java's String.strip(), UTF-8
 * checks, file reading, and a few JSON conveniences.
 */
#ifndef CLAUDE_CODE_UTIL_H
#define CLAUDE_CODE_UTIL_H

#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>

#include <cjson/cJSON.h>

/* Allocation. These abort on out-of-memory. */

void *xmalloc(size_t size);
void *xrealloc(void *pointer, size_t size);
char *xstrdup(const char *text);
char *xstrndup(const char *text, size_t length);
char *xasprintf(const char *format, ...);

typedef struct {
    char *data;
    size_t length;
    size_t capacity;
} StrBuf;

void sb_init(StrBuf *buffer);
void sb_append(StrBuf *buffer, const char *text);
void sb_append_n(StrBuf *buffer, const char *text, size_t length);
void sb_append_char(StrBuf *buffer, char c);
void sb_appendf(StrBuf *buffer, const char *format, ...);
/* Hands over the text (never NULL); the buffer is empty again afterwards. */
char *sb_finish(StrBuf *buffer);
void sb_free(StrBuf *buffer);

/* Character.isWhitespace for one code point. */
bool is_java_whitespace(long code_point);
/* String.isBlank(): empty, or nothing but whitespace. */
bool is_blank(const char *text);
/* String.strip(), stripLeading(): a new string without the surrounding whitespace. */
char *jstrip(const char *text);
char *jstrip_n(const char *text, size_t length);
const char *skip_leading_whitespace(const char *text);
/* How many whitespace code points the text starts with. */
size_t leading_whitespace_count(const char *text);
/* Skips count code points. */
const char *skip_code_points(const char *text, size_t count);
/* Whitespace as Java's regex \s sees it: [ \t\n\x0B\f\r]. */
bool is_regex_space(char c);

bool starts_with(const char *text, const char *prefix);
bool ends_with(const char *text, const char *suffix);
bool equals_ignore_case(const char *a, const char *b);

/* Decodes one UTF-8 sequence; returns -1 for a malformed one. *consumed is always >= 1. */
long utf8_decode(const char *text, size_t available, size_t *consumed);
/* NULL when the bytes are valid UTF-8, otherwise the message Java's decoder would give. */
const char *utf8_check(const char *data, size_t length);
/* A copy where each malformed sequence becomes U+FFFD, as new String(bytes, UTF_8) does. */
char *utf8_sanitize(const char *data, size_t length);
/* The length in UTF-16 code units, which is what Java's String.length() counts. */
size_t utf16_length(const char *text);
/* The prefix holding at most units UTF-16 code units, as a byte count. */
size_t utf16_prefix_bytes(const char *text, size_t units);

/*
 * Reads a whole file. On failure returns NULL and sets *error to the message
 * Java's Files.readString would carry, and *error_number to errno.
 */
char *read_file(const char *path, size_t *length, int *error_number, char **error);
/* The message of the java.nio exception for a failed operation on path. */
char *java_io_message(const char *path, int error_number);
/* The last path component. */
const char *file_name(const char *path);

/* Jackson's JsonNode.asText(): strings as they are, scalars as text, containers as "". */
char *json_as_text(const cJSON *node);
/* Jackson's asText(defaultValue): like json_as_text, but null and missing give fallback. */
char *json_as_text_or(const cJSON *node, const char *fallback);
/* Jackson's toString(): compact JSON. */
char *json_to_string(const cJSON *node);
/* Jackson's asInt(defaultValue). */
int json_as_int(const cJSON *node, int fallback);

#endif
