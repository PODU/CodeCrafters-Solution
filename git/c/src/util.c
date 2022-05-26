#include "util.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void *xmalloc(size_t size) {
    void *ptr = malloc(size ? size : 1);
    if (!ptr) die("out of memory");
    return ptr;
}

void *xrealloc(void *ptr, size_t size) {
    ptr = realloc(ptr, size ? size : 1);
    if (!ptr) die("out of memory");
    return ptr;
}

char *xstrdup(const char *text) {
    size_t len = strlen(text);
    char *copy = xmalloc(len + 1);
    memcpy(copy, text, len + 1);
    return copy;
}

void buf_append(Buf *buf, const void *data, size_t len) {
    if (buf->len + len + 1 > buf->cap) {
        size_t cap = buf->cap ? buf->cap : 64;
        while (cap < buf->len + len + 1) cap *= 2;
        buf->data = xrealloc(buf->data, cap);
        buf->cap = cap;
    }
    if (len) memcpy(buf->data + buf->len, data, len);
    buf->len += len;
    buf->data[buf->len] = '\0';
}

void buf_append_str(Buf *buf, const char *text) {
    buf_append(buf, text, strlen(text));
}

void buf_printf(Buf *buf, const char *format, ...) {
    va_list args;
    va_start(args, format);
    int needed = vsnprintf(NULL, 0, format, args);
    va_end(args);
    if (needed < 0) die("bad format string");

    char *text = xmalloc((size_t)needed + 1);
    va_start(args, format);
    vsnprintf(text, (size_t)needed + 1, format, args);
    va_end(args);
    buf_append(buf, text, (size_t)needed);
    free(text);
}

void buf_free(Buf *buf) {
    free(buf->data);
    buf->data = NULL;
    buf->len = buf->cap = 0;
}

void die(const char *format, ...) {
    va_list args;
    fflush(stdout);
    fputs("fatal: ", stderr);
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
    fputc('\n', stderr);
    exit(128);
}

char *path_join(const char *a, const char *b) {
    size_t la = strlen(a), lb = strlen(b);
    char *path = xmalloc(la + lb + 2);
    memcpy(path, a, la);
    path[la] = '/';
    memcpy(path + la + 1, b, lb + 1);
    return path;
}

void make_dirs(const char *path) {
    char *copy = xstrdup(path);
    for (char *p = copy + 1; *p; p++) {
        if (*p != '/' && *p != '\\') continue;
        char saved = *p;
        *p = '\0';
        if (make_dir(copy) != 0 && errno != EEXIST) die("can't create %s: %s", copy, strerror(errno));
        *p = saved;
    }
    if (make_dir(copy) != 0 && errno != EEXIST) die("can't create %s: %s", copy, strerror(errno));
    free(copy);
}

int read_file(const char *path, Buf *out) {
    FILE *file = fopen(path, "rb");
    if (!file) return -1;
    unsigned char chunk[65536];
    size_t n;
    while ((n = fread(chunk, 1, sizeof chunk, file)) > 0) buf_append(out, chunk, n);
    int failed = ferror(file);
    fclose(file);
    if (!out->data) buf_append(out, "", 0); /* an empty file still gets a valid buffer */
    return failed ? -1 : 0;
}

void write_file(const char *path, const void *data, size_t len) {
    FILE *file = fopen(path, "wb");
    if (!file) die("can't write %s: %s", path, strerror(errno));
    if (fwrite(data, 1, len, file) != len || fclose(file) != 0) die("can't write %s", path);
}

void to_hex(const unsigned char raw[20], char hex[41]) {
    static const char digits[] = "0123456789abcdef";
    for (int i = 0; i < 20; i++) {
        hex[2 * i] = digits[raw[i] >> 4];
        hex[2 * i + 1] = digits[raw[i] & 0x0F];
    }
    hex[40] = '\0';
}

static int hex_value(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

int from_hex(const char *hex, unsigned char raw[20]) {
    for (int i = 0; i < 20; i++) {
        int high = hex_value(hex[2 * i]);
        int low = high < 0 ? -1 : hex_value(hex[2 * i + 1]);
        if (low < 0) return -1;
        raw[i] = (unsigned char)(high << 4 | low);
    }
    return 0;
}
