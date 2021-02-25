#include "util.h"

#include <ctype.h>
#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

void *xmalloc(size_t n) {
    void *p = malloc(n ? n : 1);
    if (p == NULL) {
        fprintf(stderr, "out of memory\n");
        abort();
    }
    return p;
}

void *xcalloc(size_t count, size_t size) {
    void *p = calloc(count ? count : 1, size ? size : 1);
    if (p == NULL) {
        fprintf(stderr, "out of memory\n");
        abort();
    }
    return p;
}

void *xrealloc(void *p, size_t n) {
    void *q = realloc(p, n ? n : 1);
    if (q == NULL) {
        fprintf(stderr, "out of memory\n");
        abort();
    }
    return q;
}

Str str_dup(const char *p, size_t len) {
    Str s;
    s.p = xmalloc(len + 1);
    if (len > 0) {
        memcpy(s.p, p, len);
    }
    s.p[len] = '\0';
    s.len = len;
    return s;
}

Str str_cstr(const char *s) {
    return str_dup(s, strlen(s));
}

void str_free(Str *s) {
    free(s->p);
    s->p = NULL;
    s->len = 0;
}

bool str_eq(const Str *s, const char *lit) {
    size_t n = strlen(lit);
    return s->len == n && memcmp(s->p, lit, n) == 0;
}

bool str_eq_nocase(const Str *s, const char *lit) {
    size_t n = strlen(lit);
    if (s->len != n) {
        return false;
    }
    for (size_t i = 0; i < n; i++) {
        if (tolower((unsigned char)s->p[i]) != tolower((unsigned char)lit[i])) {
            return false;
        }
    }
    return true;
}

bool str_same(const Str *a, const Str *b) {
    return a->len == b->len && (a->len == 0 || memcmp(a->p, b->p, a->len) == 0);
}

int bytes_cmp(const char *a, size_t alen, const char *b, size_t blen) {
    size_t n = alen < blen ? alen : blen;
    int c = n ? memcmp(a, b, n) : 0;
    if (c != 0) {
        return c < 0 ? -1 : 1;
    }
    return alen < blen ? -1 : (alen > blen ? 1 : 0);
}

void buf_reserve(Buf *b, size_t extra) {
    if (b->cap - b->len >= extra) {
        return;
    }
    size_t cap = b->cap ? b->cap : 64;
    while (cap - b->len < extra) {
        cap *= 2;
    }
    b->data = xrealloc(b->data, cap);
    b->cap = cap;
}

void buf_append(Buf *b, const void *data, size_t len) {
    if (len == 0) {
        return;
    }
    buf_reserve(b, len);
    memcpy(b->data + b->len, data, len);
    b->len += len;
}

void buf_puts(Buf *b, const char *s) {
    buf_append(b, s, strlen(s));
}

void buf_printf(Buf *b, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n <= 0) {
        return;
    }
    buf_reserve(b, (size_t)n + 1);
    va_start(ap, fmt);
    vsnprintf(b->data + b->len, (size_t)n + 1, fmt, ap);
    va_end(ap);
    b->len += (size_t)n;
}

void buf_free(Buf *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

bool parse_ll(const char *p, size_t len, long long *out) {
    if (len == 0) {
        return false;
    }
    size_t i = 0;
    bool negative = false;
    if (p[0] == '-' || p[0] == '+') {
        negative = p[0] == '-';
        i = 1;
        if (len == 1) {
            return false;
        }
    }
    unsigned long long limit = negative ? (unsigned long long)LLONG_MAX + 1ULL : (unsigned long long)LLONG_MAX;
    unsigned long long value = 0;
    for (; i < len; i++) {
        unsigned char c = (unsigned char)p[i];
        if (c < '0' || c > '9') {
            return false;
        }
        unsigned long long digit = c - '0';
        if (value > (limit - digit) / 10) {
            return false;
        }
        value = value * 10 + digit;
    }
    if (negative) {
        *out = value == (unsigned long long)LLONG_MAX + 1ULL ? LLONG_MIN : -(long long)value;
    } else {
        *out = (long long)value;
    }
    return true;
}

bool parse_int(const char *p, size_t len, int *out) {
    long long value;
    if (!parse_ll(p, len, &value) || value < INT_MIN || value > INT_MAX) {
        return false;
    }
    *out = (int)value;
    return true;
}

bool parse_double(const char *p, size_t len, double *out) {
    // Java trims anything up to and including space from both ends.
    while (len > 0 && (unsigned char)p[0] <= ' ') {
        p++;
        len--;
    }
    while (len > 0 && (unsigned char)p[len - 1] <= ' ') {
        len--;
    }
    if (len == 0 || len > 4096) {
        return false;
    }

    char text[4097];
    memcpy(text, p, len);
    text[len] = '\0';
    if (memchr(text, '\0', len) != NULL) {
        return false;
    }

    // Java spells the specials "Infinity" and "NaN" and nothing else, and has no hex
    // without a binary exponent. Reject the extra spellings strtod would take.
    const char *body = text + (text[0] == '+' || text[0] == '-' ? 1 : 0);
    if (strcmp(body, "Infinity") == 0) {
        *out = text[0] == '-' ? -INFINITY : INFINITY;
        return true;
    }
    if (strcmp(body, "NaN") == 0) {
        *out = NAN;
        return true;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)text[i];
        if (!(isdigit(c) || c == '.' || c == 'e' || c == 'E' || c == '+' || c == '-')) {
            return false;
        }
    }

    char *end = NULL;
    double value = strtod(text, &end);
    if (end != text + len) {
        return false;
    }
    *out = value;
    return true;
}

int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
