#ifndef REDIS_RESP_H
#define REDIS_RESP_H

#include <stdint.h>

#include "util.h"

/* One command: its arguments, each one owned by the command. */
typedef struct {
    int argc;
    Str *argv;
} Cmd;

void cmd_free(Cmd *cmd);

/* Reply builders: each appends one RESP value to the buffer. */
void resp_simple(Buf *b, const char *text);
void resp_error(Buf *b, const char *message);
void resp_int(Buf *b, long long value);
void resp_bulk(Buf *b, const char *data, size_t len);
void resp_bulk_cstr(Buf *b, const char *text);
void resp_bulk_str(Buf *b, const Str *s);
void resp_null_bulk(Buf *b);
void resp_null_array(Buf *b);
void resp_array(Buf *b, long long count);
/* An array of bulk strings, which is also exactly how a command looks on the wire. */
void resp_command(Buf *b, int argc, const Str *argv);

/*
 * Reads commands off a file descriptor (a socket, or the AOF), buffering as it
 * goes. consumed counts every byte handed out, for replication offsets.
 */
typedef struct {
    int fd;
    char *buf;
    size_t start;
    size_t end;
    size_t cap;
    uint64_t consumed;
} Reader;

void reader_init(Reader *r, int fd);
void reader_free(Reader *r);
/* 1 with a command (argc may be 0), 0 at a clean end of input, -1 on an error or a cut-off command. */
int reader_command(Reader *r, Cmd *out);
/* One line without its line ending. 1 on success, -1 otherwise. */
int reader_line(Reader *r, Buf *line);
/* Exactly n bytes. 1 on success, -1 otherwise. */
int reader_exact(Reader *r, size_t n, Buf *out);

#endif
