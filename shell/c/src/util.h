#ifndef SHELL_UTIL_H
#define SHELL_UTIL_H

#include <stdbool.h>
#include <stddef.h>

/* A growable, always NUL-terminated byte string. */
typedef struct {
    char *data;
    size_t len;
    size_t cap;
} Str;

/* A growable array of owned C strings. */
typedef struct {
    char **items;
    size_t len;
    size_t cap;
} StrVec;

void *xmalloc(size_t size);
void *xrealloc(void *ptr, size_t size);
char *xstrdup(const char *text);
char *xstrndup(const char *text, size_t len);

void str_init(Str *s);
void str_free(Str *s);
void str_clear(Str *s);
void str_push(Str *s, char c);
void str_append(Str *s, const char *text);
void str_append_n(Str *s, const char *text, size_t len);
void str_insert(Str *s, size_t at, const char *text, size_t len);
void str_erase(Str *s, size_t at, size_t len);
/* Hands over the buffer (never NULL) and leaves s empty. */
char *str_take(Str *s);

void strvec_push(StrVec *v, char *owned);
void strvec_free(StrVec *v);
/* A NULL-terminated copy of the pointers, for execv. The strings are not copied. */
char **strvec_argv(const StrVec *v);

/* Writes all of text to fd, retrying on EINTR. Errors (such as EPIPE) are ignored. */
void write_all(int fd, const char *text, size_t len);
void write_str(int fd, const char *text);
void fdprintf(int fd, const char *format, ...) __attribute__((format(printf, 2, 3)));

bool is_executable_file(const char *path);
bool is_directory(const char *path);
bool path_exists(const char *path);

int compare_strings(const void *a, const void *b);

#endif
