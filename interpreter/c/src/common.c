#include "common.h"

#include <stdint.h>

static void out_of_memory(void) {
    fprintf(stderr, "Out of memory\n");
    exit(1);
}

void *xmalloc(size_t size) {
    void *ptr = malloc(size ? size : 1);
    if (ptr == NULL) {
        out_of_memory();
    }
    return ptr;
}

void *xcalloc(size_t count, size_t size) {
    void *ptr = calloc(count ? count : 1, size ? size : 1);
    if (ptr == NULL) {
        out_of_memory();
    }
    return ptr;
}

void *xrealloc(void *ptr, size_t size) {
    void *result = realloc(ptr, size ? size : 1);
    if (result == NULL) {
        out_of_memory();
    }
    return result;
}

char *xstrndup(const char *text, size_t length) {
    char *copy = xmalloc(length + 1);
    memcpy(copy, text, length);
    copy[length] = '\0';
    return copy;
}

/* String interning: an open-addressing hash set. */

static const char **intern_slots = NULL;
static size_t intern_capacity = 0;
static size_t intern_count = 0;

static uint32_t hash_bytes(const char *text, size_t length) {
    uint32_t hash = 2166136261u; /* FNV-1a */
    for (size_t i = 0; i < length; i++) {
        hash ^= (unsigned char)text[i];
        hash *= 16777619u;
    }
    return hash;
}

static void intern_grow(void) {
    size_t new_capacity = intern_capacity ? intern_capacity * 2 : 256;
    const char **slots = xcalloc(new_capacity, sizeof(const char *));
    for (size_t i = 0; i < intern_capacity; i++) {
        const char *s = intern_slots[i];
        if (s != NULL) {
            size_t index = hash_bytes(s, strlen(s)) & (new_capacity - 1);
            while (slots[index] != NULL) {
                index = (index + 1) & (new_capacity - 1);
            }
            slots[index] = s;
        }
    }
    free(intern_slots);
    intern_slots = slots;
    intern_capacity = new_capacity;
}

const char *intern(const char *text, size_t length) {
    if ((intern_count + 1) * 2 > intern_capacity) {
        intern_grow();
    }
    size_t index = hash_bytes(text, length) & (intern_capacity - 1);
    while (intern_slots[index] != NULL) {
        const char *s = intern_slots[index];
        if (strncmp(s, text, length) == 0 && s[length] == '\0') {
            return s;
        }
        index = (index + 1) & (intern_capacity - 1);
    }
    const char *copy = xstrndup(text, length);
    intern_slots[index] = copy;
    intern_count++;
    return copy;
}

const char *intern_cstr(const char *text) {
    return intern(text, strlen(text));
}

void sb_append(StrBuf *sb, const char *text, size_t length) {
    if (sb->length + length + 1 > sb->capacity) {
        size_t capacity = sb->capacity ? sb->capacity : 64;
        while (sb->length + length + 1 > capacity) {
            capacity *= 2;
        }
        sb->data = xrealloc(sb->data, capacity);
        sb->capacity = capacity;
    }
    memcpy(sb->data + sb->length, text, length);
    sb->length += length;
    sb->data[sb->length] = '\0';
}

void sb_puts(StrBuf *sb, const char *text) {
    sb_append(sb, text, strlen(text));
}

void sb_putc(StrBuf *sb, char c) {
    sb_append(sb, &c, 1);
}
