#include "resp.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_ARGS (1024 * 1024)
#define READ_CHUNK 16384

void cmd_free(Cmd *cmd) {
    for (int i = 0; i < cmd->argc; i++) {
        str_free(&cmd->argv[i]);
    }
    free(cmd->argv);
    cmd->argv = NULL;
    cmd->argc = 0;
}

void resp_simple(Buf *b, const char *text) {
    buf_append(b, "+", 1);
    buf_puts(b, text);
    buf_append(b, "\r\n", 2);
}

void resp_error(Buf *b, const char *message) {
    buf_append(b, "-", 1);
    buf_puts(b, message);
    buf_append(b, "\r\n", 2);
}

void resp_int(Buf *b, long long value) {
    buf_printf(b, ":%lld\r\n", value);
}

void resp_bulk(Buf *b, const char *data, size_t len) {
    buf_printf(b, "$%zu\r\n", len);
    buf_append(b, data, len);
    buf_append(b, "\r\n", 2);
}

void resp_bulk_cstr(Buf *b, const char *text) {
    resp_bulk(b, text, strlen(text));
}

void resp_bulk_str(Buf *b, const Str *s) {
    resp_bulk(b, s->p, s->len);
}

void resp_null_bulk(Buf *b) {
    buf_append(b, "$-1\r\n", 5);
}

void resp_null_array(Buf *b) {
    buf_append(b, "*-1\r\n", 5);
}

void resp_array(Buf *b, long long count) {
    buf_printf(b, "*%lld\r\n", count);
}

void resp_command(Buf *b, int argc, const Str *argv) {
    resp_array(b, argc);
    for (int i = 0; i < argc; i++) {
        resp_bulk_str(b, &argv[i]);
    }
}

void reader_init(Reader *r, int fd) {
    r->fd = fd;
    r->buf = NULL;
    r->start = 0;
    r->end = 0;
    r->cap = 0;
    r->consumed = 0;
}

void reader_free(Reader *r) {
    free(r->buf);
    r->buf = NULL;
    r->start = r->end = r->cap = 0;
}

static void consume(Reader *r, size_t n) {
    r->start += n;
    r->consumed += n;
    if (r->start == r->end) {
        r->start = r->end = 0;
    }
}

/* Reads more input into the buffer. Returns what read() returned. */
static ssize_t fill(Reader *r) {
    if (r->start == r->end) {
        r->start = r->end = 0;
    }
    if (r->cap - r->end < READ_CHUNK) {
        if (r->start > 0) {
            memmove(r->buf, r->buf + r->start, r->end - r->start);
            r->end -= r->start;
            r->start = 0;
        }
        if (r->cap - r->end < READ_CHUNK) {
            size_t cap = r->cap ? r->cap : 4 * READ_CHUNK;
            while (cap - r->end < READ_CHUNK) {
                cap *= 2;
            }
            r->buf = xrealloc(r->buf, cap);
            r->cap = cap;
        }
    }
    for (;;) {
        ssize_t n = read(r->fd, r->buf + r->end, r->cap - r->end);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n > 0) {
            r->end += (size_t)n;
        }
        return n;
    }
}

/* A "*3" or "$5" style number ending in a newline, starting at *pos. 1 = got it, 0 = need more, -1 = bad. */
static int scan_number(const char *p, size_t avail, size_t *pos, long long *value) {
    const char *nl = memchr(p + *pos, '\n', avail - *pos);
    if (nl == NULL) {
        return 0;
    }
    size_t line_end = (size_t)(nl - p);
    size_t len = line_end - *pos;
    if (len > 0 && p[line_end - 1] == '\r') {
        len--;
    }
    int number;
    if (!parse_int(p + *pos, len, &number)) {
        return -1;
    }
    *value = number;
    *pos = line_end + 1;
    return 1;
}

/*
 * Looks for one whole "*N $len data..." command in p. With fill NULL it only
 * checks; with fill set (and the check already passed) it copies the arguments out.
 */
static int scan_array(const char *p, size_t avail, Cmd *fill, size_t *total) {
    size_t pos = 1;
    long long count;
    int rc = scan_number(p, avail, &pos, &count);
    if (rc <= 0) {
        return rc;
    }
    if (count < 0 || count > MAX_ARGS) {
        return -1;
    }
    if (fill != NULL) {
        fill->argc = (int)count;
        fill->argv = count > 0 ? xcalloc((size_t)count, sizeof(Str)) : NULL;
    }
    for (long long i = 0; i < count; i++) {
        if (pos >= avail) {
            return 0;
        }
        if (p[pos] != '$') {
            return -1;
        }
        pos++;
        long long len;
        rc = scan_number(p, avail, &pos, &len);
        if (rc <= 0) {
            return rc;
        }
        if (len < 0) {
            return -1;
        }
        if (avail - pos < (size_t)len + 2) {
            return 0;
        }
        if (fill != NULL) {
            fill->argv[i] = str_dup(p + pos, (size_t)len);
        }
        pos += (size_t)len + 2; // the value, then a \r\n we don't bother checking
    }
    *total = pos;
    return 1;
}

static bool is_space(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '\f' || c == '\r';
}

/* An "inline" command, which is what you get from typing into telnet or nc. */
static int scan_inline(const char *p, size_t avail, Cmd *out, size_t *total) {
    const char *nl = avail > 1 ? memchr(p + 1, '\n', avail - 1) : NULL;
    if (nl == NULL) {
        return 0;
    }
    size_t len = (size_t)(nl - p);
    *total = len + 1;
    if (len > 1 && p[len - 1] == '\r') {
        len--;
    }

    size_t from = 0;
    while (from < len && (unsigned char)p[from] <= ' ') {
        from++;
    }
    while (len > from && (unsigned char)p[len - 1] <= ' ') {
        len--;
    }

    int words = 0;
    for (size_t i = from; i < len;) {
        while (i < len && is_space((unsigned char)p[i])) {
            i++;
        }
        if (i < len) {
            words++;
        }
        while (i < len && !is_space((unsigned char)p[i])) {
            i++;
        }
    }

    out->argc = words;
    out->argv = words > 0 ? xcalloc((size_t)words, sizeof(Str)) : NULL;
    int w = 0;
    for (size_t i = from; i < len;) {
        while (i < len && is_space((unsigned char)p[i])) {
            i++;
        }
        size_t word = i;
        while (i < len && !is_space((unsigned char)p[i])) {
            i++;
        }
        if (i > word) {
            out->argv[w++] = str_dup(p + word, i - word);
        }
    }
    return 1;
}

static int parse_buffered(Reader *r, Cmd *out) {
    const char *p = r->buf + r->start;
    size_t avail = r->end - r->start;
    if (avail == 0) {
        return 0;
    }
    size_t total = 0;
    int rc;
    if (p[0] != '*') {
        rc = scan_inline(p, avail, out, &total);
    } else {
        rc = scan_array(p, avail, NULL, &total);
        if (rc == 1) {
            scan_array(p, avail, out, &total);
        }
    }
    if (rc == 1) {
        consume(r, total);
    }
    return rc;
}

int reader_command(Reader *r, Cmd *out) {
    out->argc = 0;
    out->argv = NULL;
    for (;;) {
        int rc = parse_buffered(r, out);
        if (rc != 0) {
            return rc;
        }
        ssize_t n = fill(r);
        if (n == 0) {
            return r->start == r->end ? 0 : -1;
        }
        if (n < 0) {
            return -1;
        }
    }
}

int reader_line(Reader *r, Buf *line) {
    line->len = 0;
    size_t searched = 0;
    for (;;) {
        size_t avail = r->end - r->start;
        const char *p = r->buf + r->start;
        const char *nl = avail > searched ? memchr(p + searched, '\n', avail - searched) : NULL;
        if (nl != NULL) {
            size_t len = (size_t)(nl - p);
            size_t total = len + 1;
            if (len > 0 && p[len - 1] == '\r') {
                len--;
            }
            buf_append(line, p, len);
            consume(r, total);
            return 1;
        }
        searched = avail;
        if (fill(r) <= 0) {
            return -1;
        }
    }
}

int reader_exact(Reader *r, size_t n, Buf *out) {
    out->len = 0;
    while (r->end - r->start < n) {
        // Large snapshots: take what's buffered so far, then keep reading.
        size_t avail = r->end - r->start;
        if (avail > 0) {
            buf_append(out, r->buf + r->start, avail);
            consume(r, avail);
            n -= avail;
        }
        if (fill(r) <= 0) {
            return -1;
        }
    }
    buf_append(out, r->buf + r->start, n);
    consume(r, n);
    return 1;
}
