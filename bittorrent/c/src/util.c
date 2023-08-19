#include "util.h"

#include <limits.h>
#include <stdarg.h>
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

void *xcalloc(size_t count, size_t size) {
    void *pointer = calloc(count == 0 ? 1 : count, size == 0 ? 1 : size);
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

char *xstrdup(const char *text) {
    return xstrndup(text, strlen(text));
}

char *xstrndup(const char *text, size_t length) {
    char *copy = xmalloc(length + 1);
    memcpy(copy, text, length);
    copy[length] = '\0';
    return copy;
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

void buffer_append_u32(Buffer *buffer, uint32_t value) {
    unsigned char bytes[4] = {
        (unsigned char) (value >> 24), (unsigned char) (value >> 16),
        (unsigned char) (value >> 8), (unsigned char) value,
    };
    buffer_append(buffer, bytes, 4);
}

void buffer_append_text(Buffer *buffer, const char *text) {
    buffer_append(buffer, text, strlen(text));
}

void buffer_printf(Buffer *buffer, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    va_list copy;
    va_copy(copy, arguments);
    int needed = vsnprintf(NULL, 0, format, copy);
    va_end(copy);
    if (needed > 0) {
        char *text = xmalloc((size_t) needed + 1);
        vsnprintf(text, (size_t) needed + 1, format, arguments);
        buffer_append(buffer, text, (size_t) needed);
        free(text);
    }
    va_end(arguments);
}

void buffer_free(Buffer *buffer) {
    free(buffer->data);
    *buffer = (Buffer) { 0 };
}

uint32_t read_u32(const unsigned char *bytes) {
    return ((uint32_t) bytes[0] << 24) | ((uint32_t) bytes[1] << 16)
         | ((uint32_t) bytes[2] << 8) | (uint32_t) bytes[3];
}

void hex_encode(const unsigned char *bytes, size_t length, char *out) {
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < length; i++) {
        out[2 * i] = digits[bytes[i] >> 4];
        out[2 * i + 1] = digits[bytes[i] & 0x0F];
    }
    out[2 * length] = '\0';
}

bool parse_long(const char *text, size_t length, long long *value) {
    size_t i = 0;
    bool negative = length > 0 && text[0] == '-';
    if (length > 0 && (text[0] == '-' || text[0] == '+')) {
        i++;
    }
    if (i == length) {
        return false;
    }
    unsigned long long limit = negative ? (unsigned long long) LLONG_MAX + 1 : (unsigned long long) LLONG_MAX;
    unsigned long long magnitude = 0;
    for (; i < length; i++) {
        if (text[i] < '0' || text[i] > '9') {
            return false;
        }
        unsigned digit = (unsigned) (text[i] - '0');
        if (magnitude > (limit - digit) / 10) {
            return false;
        }
        magnitude = magnitude * 10 + digit;
    }
    if (negative) {
        *value = magnitude == (unsigned long long) LLONG_MAX + 1 ? LLONG_MIN : -(long long) magnitude;
    } else {
        *value = (long long) magnitude;
    }
    return true;
}

bool parse_int(const char *text, int *value) {
    long long wide;
    if (!parse_long(text, strlen(text), &wide) || wide < INT_MIN || wide > INT_MAX) {
        return false;
    }
    *value = (int) wide;
    return true;
}

static _Thread_local char error_message[512];

void set_error(const char *format, ...) {
    // Format into a scratch copy first, so a caller can pass last_error() as an argument.
    char message[sizeof error_message];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(message, sizeof message, format, arguments);
    va_end(arguments);
    memcpy(error_message, message, sizeof message);
}

const char *last_error(void) {
    return error_message;
}
