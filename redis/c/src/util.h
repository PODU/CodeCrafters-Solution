#ifndef REDIS_UTIL_H
#define REDIS_UTIL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* A byte string. p always points at len bytes plus a terminating NUL, but the
 * NUL is only a convenience: values are binary and may contain NULs themselves. */
typedef struct {
    char *p;
    size_t len;
} Str;

/* A growable byte buffer, used for building replies. */
typedef struct {
    char *data;
    size_t len;
    size_t cap;
} Buf;

void *xmalloc(size_t n);
void *xcalloc(size_t count, size_t size);
void *xrealloc(void *p, size_t n);

Str str_dup(const char *p, size_t len);
Str str_cstr(const char *s);
void str_free(Str *s);
bool str_eq(const Str *s, const char *lit);
bool str_eq_nocase(const Str *s, const char *lit);
bool str_same(const Str *a, const Str *b);
/* Same ordering as Java's String.compareTo on Latin-1 text: unsigned bytes, then length. */
int bytes_cmp(const char *a, size_t alen, const char *b, size_t blen);

void buf_reserve(Buf *b, size_t extra);
void buf_append(Buf *b, const void *data, size_t len);
void buf_puts(Buf *b, const char *s);
void buf_printf(Buf *b, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
void buf_free(Buf *b);

/* Strict integer parsing, like Java's Long.parseLong / Integer.parseInt. */
bool parse_ll(const char *p, size_t len, long long *out);
bool parse_int(const char *p, size_t len, int *out);
/* Like Java's Double.parseDouble (close enough for everything the commands need). */
bool parse_double(const char *p, size_t len, double *out);

/* Milliseconds since the epoch, on the same clock pthread_cond_timedwait uses. */
int64_t now_ms(void);

#endif
