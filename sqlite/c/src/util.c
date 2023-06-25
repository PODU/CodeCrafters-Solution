#include "util.h"

#include <ctype.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void fail(const char *format, ...) {
    fflush(stdout);
    va_list arguments;
    va_start(arguments, format);
    fputs("Error: ", stderr);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
    exit(1);
}

void *xmalloc(size_t size) {
    void *pointer = malloc(size == 0 ? 1 : size);
    if (pointer == NULL) {
        fprintf(stderr, "out of memory\n");
        abort();
    }
    return pointer;
}

void *xrealloc(void *pointer, size_t size) {
    pointer = realloc(pointer, size == 0 ? 1 : size);
    if (pointer == NULL) {
        fprintf(stderr, "out of memory\n");
        abort();
    }
    return pointer;
}

char *xstrndup(const char *text, size_t length) {
    char *copy = xmalloc(length + 1);
    memcpy(copy, text, length);
    copy[length] = '\0';
    return copy;
}

void *grow(void *items, size_t count, size_t *capacity, size_t item_size) {
    if (count < *capacity) {
        return items;
    }
    *capacity = *capacity == 0 ? 4 : *capacity * 2;
    return xrealloc(items, *capacity * item_size);
}

void *arena_alloc(Arena *arena, size_t size) {
    arena->blocks = grow(arena->blocks, arena->count, &arena->capacity, sizeof *arena->blocks);
    void *block = xmalloc(size);
    arena->blocks[arena->count++] = block;
    return block;
}

char *arena_strndup(Arena *arena, const char *text, size_t length) {
    char *copy = arena_alloc(arena, length + 1);
    memcpy(copy, text, length);
    copy[length] = '\0';
    return copy;
}

void *arena_grow(Arena *arena, void *items, size_t count, size_t *capacity, size_t item_size) {
    if (count < *capacity) {
        return items;
    }
    *capacity = *capacity == 0 ? 4 : *capacity * 2;
    void *bigger = arena_alloc(arena, *capacity * item_size);
    if (count > 0) {
        memcpy(bigger, items, count * item_size);
    }
    return bigger;
}

void arena_free(Arena *arena) {
    for (size_t i = 0; i < arena->count; i++) {
        free(arena->blocks[i]);
    }
    free(arena->blocks);
    *arena = (Arena) { 0 };
}

void buffer_append(Buffer *buffer, const void *bytes, size_t length) {
    if (buffer->length + length > buffer->capacity) {
        size_t capacity = buffer->capacity == 0 ? 64 : buffer->capacity;
        while (capacity < buffer->length + length) {
            capacity *= 2;
        }
        buffer->data = xrealloc(buffer->data, capacity);
        buffer->capacity = capacity;
    }
    if (length > 0) {
        memcpy(buffer->data + buffer->length, bytes, length);
        buffer->length += length;
    }
}

void buffer_append_byte(Buffer *buffer, unsigned char byte) {
    buffer_append(buffer, &byte, 1);
}

void buffer_append_string(Buffer *buffer, const char *text) {
    buffer_append(buffer, text, strlen(text));
}

void buffer_free(Buffer *buffer) {
    free(buffer->data);
    *buffer = (Buffer) { 0 };
}

bool ascii_equals_ignore_case(const char *a, const char *b) {
    for (; *a != '\0' && *b != '\0'; a++, b++) {
        if (tolower((unsigned char) *a) != tolower((unsigned char) *b)) {
            return false;
        }
    }
    return *a == *b;
}

bool ascii_contains_ignore_case(const char *text, const char *part) {
    size_t part_length = strlen(part);
    for (; *text != '\0'; text++) {
        size_t i = 0;
        while (i < part_length && text[i] != '\0'
                && tolower((unsigned char) text[i]) == tolower((unsigned char) part[i])) {
            i++;
        }
        if (i == part_length) {
            return true;
        }
    }
    return part_length == 0;
}

bool starts_with(const char *text, const char *prefix) {
    return strncmp(text, prefix, strlen(prefix)) == 0;
}
