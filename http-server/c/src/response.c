#define _GNU_SOURCE
#include "response.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

#include <zlib.h>

#include "util.h"

static const char *reason(int status) {
    switch (status) {
        case 200: return "OK";
        case 201: return "Created";
        case 400: return "Bad Request";
        case 403: return "Forbidden";
        case 404: return "Not Found";
        case 405: return "Method Not Allowed";
        case 413: return "Content Too Large";
        case 431: return "Request Header Fields Too Large";
        case 500: return "Internal Server Error";
        case 501: return "Not Implemented";
        case 505: return "HTTP Version Not Supported";
        default: return "Unknown";
    }
}

void response_init(Response *response, int status) {
    memset(response, 0, sizeof *response);
    response->status = status;
}

void response_text(Response *response, const char *text, size_t length) {
    response_init(response, 200);
    unsigned char *body = xmalloc(length);
    memcpy(body, text, length);
    response_body(response, "text/plain", body, length);
}

void response_header(Response *response, const char *name, const char *value) {
    for (size_t i = 0; i < response->header_count; i++) {
        if (strcmp(response->headers[i].name, name) == 0) {
            response->headers[i].value = value;
            return;
        }
    }
    response->headers[response->header_count].name = name;
    response->headers[response->header_count].value = value;
    response->header_count++;
}

void response_body(Response *response, const char *content_type, unsigned char *body, size_t length) {
    response_header(response, "Content-Type", content_type);
    free(response->body);
    response->body = body;
    response->body_length = length;
}

bool response_gzip(Response *response) {
    z_stream stream;
    memset(&stream, 0, sizeof stream);
    // 15 is zlib's usual window size; adding 16 asks for a gzip wrapper instead of a zlib one.
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        errno = ENOMEM;
        return false;
    }
    uLong capacity = deflateBound(&stream, (uLong) response->body_length);
    unsigned char *compressed = xmalloc(capacity);
    stream.next_in = response->body;
    stream.avail_in = (uInt) response->body_length;
    stream.next_out = compressed;
    stream.avail_out = (uInt) capacity;
    int result = deflate(&stream, Z_FINISH);
    size_t compressed_length = stream.total_out;
    deflateEnd(&stream);
    if (result != Z_STREAM_END) {
        free(compressed);
        errno = ENOMEM;
        return false;
    }
    free(response->body);
    response->body = compressed;
    response->body_length = compressed_length;
    response_header(response, "Content-Encoding", "gzip");
    return true;
}

bool response_has_body(const Response *response) {
    return response->body_length > 0;
}

static bool write_all(int fd, const void *data, size_t length) {
    const char *bytes = data;
    while (length > 0) {
        ssize_t sent = send(fd, bytes, length, 0);
        if (sent < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        bytes += sent;
        length -= (size_t) sent;
    }
    return true;
}

bool response_write(int fd, const Response *response, bool include_body) {
    size_t capacity = 128;
    for (size_t i = 0; i < response->header_count; i++) {
        capacity += strlen(response->headers[i].name) + strlen(response->headers[i].value) + 4;
    }
    // The head and body go out in a single send. Sent separately, Nagle's algorithm
    // could hold the body back until the client acknowledged the head.
    size_t body_length = include_body ? response->body_length : 0;
    char *message = xmalloc(capacity + body_length);
    int length = snprintf(message, capacity, "HTTP/1.1 %d %s\r\n", response->status, reason(response->status));
    for (size_t i = 0; i < response->header_count; i++) {
        length += snprintf(message + length, capacity - (size_t) length, "%s: %s\r\n",
                response->headers[i].name, response->headers[i].value);
    }
    // Content-Length is always sent, even when it's 0. Without it, a client on a
    // kept-alive connection can't tell where this response ends and the next begins.
    length += snprintf(message + length, capacity - (size_t) length, "Content-Length: %zu\r\n\r\n", response->body_length);
    if (body_length > 0) {
        memcpy(message + length, response->body, body_length);
    }
    bool ok = write_all(fd, message, (size_t) length + body_length);
    free(message);
    return ok;
}

void response_free(Response *response) {
    free(response->body);
    response->body = NULL;
    response->body_length = 0;
}
