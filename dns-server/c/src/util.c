#include "util.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

void *grow(void *items, size_t count, size_t *capacity, size_t item_size) {
    if (count < *capacity) {
        return items;
    }
    *capacity = *capacity == 0 ? 4 : *capacity * 2;
    return xrealloc(items, *capacity * item_size);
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

void buffer_append_u16(Buffer *buffer, unsigned value) {
    unsigned char bytes[2] = { (unsigned char) (value >> 8), (unsigned char) value };
    buffer_append(buffer, bytes, 2);
}

Buffer buffer_copy(const Buffer *buffer) {
    Buffer copy = { 0 };
    buffer_append(&copy, buffer->data, buffer->length);
    return copy;
}

void buffer_free(Buffer *buffer) {
    free(buffer->data);
    *buffer = (Buffer) { 0 };
}

bool parse_int(const char *text, int *value) {
    bool negative = *text == '-';
    if (*text == '-' || *text == '+') {
        text++;
    }
    if (*text == '\0') {
        return false;
    }
    long long limit = negative ? -(long long) INT_MIN : INT_MAX;
    long long magnitude = 0;
    for (; *text != '\0'; text++) {
        if (*text < '0' || *text > '9') {
            return false;
        }
        magnitude = magnitude * 10 + (*text - '0');
        if (magnitude > limit) {
            return false;
        }
    }
    *value = (int) (negative ? -magnitude : magnitude);
    return true;
}
