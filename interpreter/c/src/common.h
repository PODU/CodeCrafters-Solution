#ifndef LOX_COMMON_H
#define LOX_COMMON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Allocation helpers that never return NULL (they abort on exhaustion). */
void *xmalloc(size_t size);
void *xcalloc(size_t count, size_t size);
void *xrealloc(void *ptr, size_t size);
char *xstrndup(const char *text, size_t length);

/* Returns a canonical copy of the text, so equal names share one pointer. */
const char *intern(const char *text, size_t length);
const char *intern_cstr(const char *text);

/* A growable array: any struct with items/count/capacity fields works. */
#define LIST_PUSH(list, item)                                                        \
    do {                                                                             \
        if ((list).count == (list).capacity) {                                       \
            (list).capacity = (list).capacity ? (list).capacity * 2 : 4;             \
            (list).items = xrealloc((list).items, sizeof(*(list).items) * (size_t)(list).capacity); \
        }                                                                            \
        (list).items[(list).count] = (item);                                         \
        (list).count++;                                                              \
    } while (0)

/* A growable byte string. */
typedef struct {
    char *data;
    size_t length;
    size_t capacity;
} StrBuf;

void sb_append(StrBuf *sb, const char *text, size_t length);
void sb_puts(StrBuf *sb, const char *text);
void sb_putc(StrBuf *sb, char c);

#endif
