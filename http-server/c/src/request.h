/*
 * One parsed HTTP/1.x request, and the code that reads it off a socket.
 */
#ifndef HTTP_SERVER_REQUEST_H
#define HTTP_SERVER_REQUEST_H

#include <stdbool.h>
#include <stddef.h>

#define REQUEST_MAX_HEADERS 100

/** Buffered reads from a connection's socket, so lines can be read a byte at a time cheaply. */
typedef struct {
    int fd;
    unsigned char buffer[8192];
    size_t position;
    size_t length;
} Reader;

typedef struct {
    char *name;
    char *value;
} Header;

/** Header names are stored in lower case, since they're case-insensitive. */
typedef struct {
    char *method;
    char *target;
    char *version;
    Header headers[REQUEST_MAX_HEADERS];
    size_t header_count;
    unsigned char *body;
    size_t body_length;
} Request;

typedef enum {
    READ_OK,
    READ_CLOSED,   /* the client closed the connection cleanly between requests */
    READ_BAD,      /* the request was malformed; *status is the error to answer with, usually 400 */
    READ_IO_ERROR, /* the socket failed or timed out; there's nobody to answer */
} ReadResult;

void reader_init(Reader *in, int fd);

/** Reads the next request. On READ_OK the caller owns it and frees it with request_free. */
ReadResult request_read(Reader *in, Request *request, int *status);

void request_free(Request *request);

/** The header's value, or NULL. name is matched case-insensitively. */
const char *request_header(const Request *request, const char *name);

/** How long the path part of the target is, without any "?query". */
size_t request_path_length(const Request *request);

/**
 * Should the connection stay open after this request? HTTP/1.1 keeps it
 * open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
 */
bool request_keep_alive(const Request *request);

#endif
