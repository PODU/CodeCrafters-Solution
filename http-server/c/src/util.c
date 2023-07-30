#include "util.h"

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

char *xstrndup(const char *text, size_t length) {
    char *copy = xmalloc(length + 1);
    memcpy(copy, text, length);
    copy[length] = '\0';
    return copy;
}

static char lower(char c) {
    return c >= 'A' && c <= 'Z' ? (char) (c - 'A' + 'a') : c;
}

void ascii_lower(char *text) {
    for (; *text != '\0'; text++) {
        *text = lower(*text);
    }
}

bool ascii_equals_ignore_case(const char *a, const char *b) {
    for (; *a != '\0' && *b != '\0'; a++, b++) {
        if (lower(*a) != lower(*b)) {
            return false;
        }
    }
    return *a == *b;
}

/** The characters Java's Character.isWhitespace accepts, within the single-byte range. */
static bool is_whitespace(unsigned char c) {
    return c == ' ' || (c >= '\t' && c <= '\r') || (c >= 0x1C && c <= 0x1F);
}

char *strip_copy(const char *text, size_t length) {
    size_t start = 0;
    while (start < length && is_whitespace((unsigned char) text[start])) {
        start++;
    }
    while (length > start && is_whitespace((unsigned char) text[length - 1])) {
        length--;
    }
    return xstrndup(text + start, length - start);
}

static int digit_value(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    c = lower(c);
    return c >= 'a' && c <= 'z' ? c - 'a' + 10 : -1;
}

bool parse_integer(const char *text, int base, long long max, long long *value) {
    bool negative = *text == '-';
    if (*text == '-' || *text == '+') {
        text++;
    }
    if (*text == '\0') {
        return false;
    }
    unsigned long long limit = negative ? (unsigned long long) max + 1 : (unsigned long long) max;
    unsigned long long magnitude = 0;
    for (; *text != '\0'; text++) {
        int digit = digit_value(*text);
        if (digit < 0 || digit >= base || magnitude > (limit - (unsigned long long) digit) / (unsigned long long) base) {
            return false;
        }
        magnitude = magnitude * (unsigned long long) base + (unsigned long long) digit;
    }
    *value = negative ? -(long long) (magnitude - 1) - 1 : (long long) magnitude;
    return true;
}
