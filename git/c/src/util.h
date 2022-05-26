#ifndef UTIL_H
#define UTIL_H

#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#include <direct.h>
#define make_dir(path) _mkdir(path)
#else
#include <sys/stat.h>
#define make_dir(path) mkdir((path), 0755)
#endif

/* A growable byte buffer. Always NUL-terminated, so text can be used as a C string. */
typedef struct {
    unsigned char *data;
    size_t len;
    size_t cap;
} Buf;

#define BUF_INIT {NULL, 0, 0}

void buf_append(Buf *buf, const void *data, size_t len);
void buf_append_str(Buf *buf, const char *text);
void buf_printf(Buf *buf, const char *format, ...);
void buf_free(Buf *buf);

/* Like git: print "fatal: ..." and exit with 128. */
_Noreturn void die(const char *format, ...);

void *xmalloc(size_t size);
void *xrealloc(void *ptr, size_t size);
char *xstrdup(const char *text);
char *path_join(const char *a, const char *b);

/* mkdir -p */
void make_dirs(const char *path);

/* Returns 0 and fills `out`, or -1 if the file can't be read. */
int read_file(const char *path, Buf *out);
void write_file(const char *path, const void *data, size_t len);

void to_hex(const unsigned char raw[20], char hex[41]);
int from_hex(const char *hex, unsigned char raw[20]);

#endif
