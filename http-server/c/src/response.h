/*
 * An HTTP response, built up and then written out in one go.
 */
#ifndef HTTP_SERVER_RESPONSE_H
#define HTTP_SERVER_RESPONSE_H

#include <stdbool.h>
#include <stddef.h>

/* Content-Type, Allow, Content-Encoding and Connection are the most any response carries. */
#define RESPONSE_MAX_HEADERS 4

/* Header names and values are string literals, so the response doesn't own them. */
typedef struct {
    const char *name;
    const char *value;
} ResponseHeader;

typedef struct {
    int status;
    ResponseHeader headers[RESPONSE_MAX_HEADERS];
    size_t header_count;
    unsigned char *body; /* owned; NULL when empty */
    size_t body_length;
} Response;

void response_init(Response *response, int status);

/** A 200 with a copy of text[0..length) as its text/plain body. */
void response_text(Response *response, const char *text, size_t length);

/** Sets a header, replacing an earlier value for the same name but keeping its place. */
void response_header(Response *response, const char *name, const char *value);

/** Sets the body, which the response takes ownership of, and its Content-Type. */
void response_body(Response *response, const char *content_type, unsigned char *body, size_t length);

/**
 * Compresses the body with gzip. Content-Length, added when writing, then gives
 * the compressed size. Returns false, leaving the body as it was, if zlib fails.
 */
bool response_gzip(Response *response);

bool response_has_body(const Response *response);

/** A response to HEAD gets the same headers as GET would, but no body. Returns false if the socket failed. */
bool response_write(int fd, const Response *response, bool include_body);

void response_free(Response *response);

#endif
