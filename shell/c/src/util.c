#define _GNU_SOURCE
#include "util.h"

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

void *xmalloc(size_t size) {
    void *ptr = malloc(size ? size : 1);
    if (!ptr) {
        perror("malloc");
        exit(1);
    }
    return ptr;
}

void *xrealloc(void *ptr, size_t size) {
    void *grown = realloc(ptr, size ? size : 1);
    if (!grown) {
        perror("realloc");
        exit(1);
    }
    return grown;
}

char *xstrdup(const char *text) { return xstrndup(text, strlen(text)); }

char *xstrndup(const char *text, size_t len) {
    char *copy = xmalloc(len + 1);
    memcpy(copy, text, len);
    copy[len] = '\0';
    return copy;
}

void str_init(Str *s) {
    s->cap = 16;
    s->len = 0;
    s->data = xmalloc(s->cap);
    s->data[0] = '\0';
}

void str_free(Str *s) {
    free(s->data);
    s->data = NULL;
    s->len = s->cap = 0;
}

void str_clear(Str *s) {
    s->len = 0;
    s->data[0] = '\0';
}

static void str_reserve(Str *s, size_t extra) {
    if (s->len + extra + 1 > s->cap) {
        while (s->len + extra + 1 > s->cap) s->cap *= 2;
        s->data = xrealloc(s->data, s->cap);
    }
}

void str_push(Str *s, char c) { str_append_n(s, &c, 1); }

void str_append(Str *s, const char *text) { str_append_n(s, text, strlen(text)); }

void str_append_n(Str *s, const char *text, size_t len) {
    str_reserve(s, len);
    memcpy(s->data + s->len, text, len);
    s->len += len;
    s->data[s->len] = '\0';
}

void str_insert(Str *s, size_t at, const char *text, size_t len) {
    str_reserve(s, len);
    memmove(s->data + at + len, s->data + at, s->len - at + 1);
    memcpy(s->data + at, text, len);
    s->len += len;
}

void str_erase(Str *s, size_t at, size_t len) {
    memmove(s->data + at, s->data + at + len, s->len - at - len + 1);
    s->len -= len;
}

char *str_take(Str *s) {
    char *data = s->data;
    str_init(s);
    return data;
}

void strvec_push(StrVec *v, char *owned) {
    if (v->len == v->cap) {
        v->cap = v->cap ? v->cap * 2 : 8;
        v->items = xrealloc(v->items, v->cap * sizeof *v->items);
    }
    v->items[v->len++] = owned;
}

void strvec_free(StrVec *v) {
    for (size_t i = 0; i < v->len; i++) free(v->items[i]);
    free(v->items);
    v->items = NULL;
    v->len = v->cap = 0;
}

char **strvec_argv(const StrVec *v) {
    char **argv = xmalloc((v->len + 1) * sizeof *argv);
    for (size_t i = 0; i < v->len; i++) argv[i] = v->items[i];
    argv[v->len] = NULL;
    return argv;
}

void write_all(int fd, const char *text, size_t len) {
    while (len > 0) {
        ssize_t written = write(fd, text, len);
        if (written < 0) {
            if (errno == EINTR) continue;
            return; /* the reader has gone away */
        }
        text += written;
        len -= (size_t)written;
    }
}

void write_str(int fd, const char *text) { write_all(fd, text, strlen(text)); }

void fdprintf(int fd, const char *format, ...) {
    va_list args;
    va_start(args, format);
    char *text = NULL;
    int len = vasprintf(&text, format, args);
    va_end(args);
    if (len >= 0) {
        write_all(fd, text, (size_t)len);
        free(text);
    }
}

bool is_executable_file(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode) && access(path, X_OK) == 0;
}

bool is_directory(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

bool path_exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0;
}

int compare_strings(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}
