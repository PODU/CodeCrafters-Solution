#define _GNU_SOURCE
#include "request.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

#include "util.h"

#define MAX_LINE (8 * 1024)
#define MAX_BODY (16 * 1024 * 1024)

void reader_init(Reader *in, int fd) {
    in->fd = fd;
    in->position = 0;
    in->length = 0;
}

/** The next byte, or -1 at the end of the stream, or -2 if the socket failed or timed out. */
static int read_byte(Reader *in) {
    if (in->position == in->length) {
        ssize_t received;
        do {
            received = recv(in->fd, in->buffer, sizeof in->buffer, 0);
        } while (received < 0 && errno == EINTR);
        if (received <= 0) {
            return received == 0 ? -1 : -2;
        }
        in->position = 0;
        in->length = (size_t) received;
    }
    return in->buffer[in->position++];
}

/** Reads exactly length bytes unless the stream ends first. Returns how many arrived, or -1 on a socket error. */
static ssize_t read_bytes(Reader *in, unsigned char *destination, size_t length) {
    size_t done = 0;
    while (done < length) {
        if (in->position == in->length) {
            int b = read_byte(in);
            if (b < 0) {
                return b == -1 ? (ssize_t) done : -1;
            }
            destination[done++] = (unsigned char) b;
            continue;
        }
        size_t available = in->length - in->position;
        size_t take = available < length - done ? available : length - done;
        memcpy(destination + done, in->buffer + in->position, take);
        in->position += take;
        done += take;
    }
    return (ssize_t) done;
}

/**
 * Reads one line into line (which holds MAX_LINE + 1 bytes), without its line
 * ending. Lines should end in CRLF, but a bare LF is accepted too. Returns
 * READ_CLOSED at the end of the stream if nothing was read.
 */
static ReadResult read_line(Reader *in, char *line, int *status) {
    size_t length = 0;
    while (true) {
        int b = read_byte(in);
        if (b == -2) {
            return READ_IO_ERROR;
        }
        if (b == -1) {
            if (length == 0) {
                return READ_CLOSED;
            }
            *status = 400; // connection closed in the middle of a line
            return READ_BAD;
        }
        if (b == '\n') {
            break;
        }
        if (length == MAX_LINE) {
            *status = 431; // line too long
            return READ_BAD;
        }
        line[length++] = (char) b;
    }
    if (length > 0 && line[length - 1] == '\r') {
        length--;
    }
    line[length] = '\0';
    return READ_OK;
}

static ReadResult bad(int *status, int code) {
    *status = code;
    return READ_BAD;
}

/** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
static ReadResult read_chunked(Reader *in, Request *request, int *status) {
    char line[MAX_LINE + 1];
    while (true) {
        ReadResult result = read_line(in, line, status);
        if (result == READ_CLOSED) {
            return bad(status, 400); // connection closed in the middle of a chunked body
        }
        if (result != READ_OK) {
            return result;
        }
        // Chunk extensions can follow the size after a ';'. They're ignored.
        char *hex = strip_copy(line, strcspn(line, ";"));
        long long size;
        bool parsed = parse_integer(hex, 16, 0x7FFFFFFF, &size);
        free(hex);
        if (!parsed) {
            return bad(status, 400);
        }
        if (size < 0 || request->body_length + (size_t) size > MAX_BODY) {
            return bad(status, 413);
        }
        if (size == 0) {
            // Optional trailer headers follow the last chunk, up to a blank line.
            do {
                result = read_line(in, line, status);
            } while (result == READ_OK && line[0] != '\0');
            return result == READ_CLOSED ? READ_OK : result;
        }
        request->body = xrealloc(request->body, request->body_length + (size_t) size);
        ssize_t got = read_bytes(in, request->body + request->body_length, (size_t) size);
        if (got < 0) {
            return READ_IO_ERROR;
        }
        if ((size_t) got < (size_t) size) {
            return bad(status, 400); // connection closed in the middle of a chunk
        }
        request->body_length += (size_t) size;
        result = read_line(in, line, status); // the CRLF after each chunk's data
        if (result == READ_BAD || result == READ_IO_ERROR) {
            return result;
        }
    }
}

static ReadResult read_body(Reader *in, Request *request, int *status) {
    const char *transfer_encoding = request_header(request, "transfer-encoding");
    if (transfer_encoding != NULL) {
        if (!ascii_equals_ignore_case(transfer_encoding, "chunked")) {
            return bad(status, 501);
        }
        return read_chunked(in, request, status);
    }

    const char *content_length = request_header(request, "content-length");
    if (content_length == NULL) {
        return READ_OK;
    }
    long long length;
    if (!parse_integer(content_length, 10, 0x7FFFFFFFFFFFFFFFLL, &length) || length < 0) {
        return bad(status, 400);
    }
    if (length > MAX_BODY) {
        return bad(status, 413);
    }
    request->body = xmalloc((size_t) length);
    ssize_t got = read_bytes(in, request->body, (size_t) length);
    if (got < 0) {
        return READ_IO_ERROR;
    }
    if (got < length) {
        return bad(status, 400); // connection closed before the whole body arrived
    }
    request->body_length = (size_t) length;
    return READ_OK;
}

/** Splits "METHOD TARGET VERSION" in place. Returns false unless there are exactly three parts. */
static bool split_request_line(char *line, char *parts[3]) {
    // Trailing spaces are dropped, the way Java's String.split drops trailing empty parts.
    size_t end = strlen(line);
    while (end > 0 && line[end - 1] == ' ') {
        line[--end] = '\0';
    }
    char *first = strchr(line, ' ');
    char *second = first == NULL ? NULL : strchr(first + 1, ' ');
    if (second == NULL || strchr(second + 1, ' ') != NULL || first == line || second == first + 1) {
        return false;
    }
    *first = '\0';
    *second = '\0';
    parts[0] = line;
    parts[1] = first + 1;
    parts[2] = second + 1;
    return true;
}

static ReadResult read_headers(Reader *in, Request *request, int *status) {
    char line[MAX_LINE + 1];
    while (true) {
        ReadResult result = read_line(in, line, status);
        if (result == READ_CLOSED) {
            return bad(status, 400); // connection closed in the middle of the headers
        }
        if (result != READ_OK) {
            return result;
        }
        if (line[0] == '\0') {
            return READ_OK; // a blank line ends the headers
        }
        if (request->header_count >= REQUEST_MAX_HEADERS) {
            return bad(status, 431);
        }
        char *colon = strchr(line, ':');
        if (colon == NULL || colon == line) {
            return bad(status, 400);
        }
        char *name = strip_copy(line, (size_t) (colon - line));
        ascii_lower(name);
        char *value = strip_copy(colon + 1, strlen(colon + 1));

        // A repeated header is the same as one header with the values joined by commas.
        Header *existing = NULL;
        for (size_t i = 0; i < request->header_count; i++) {
            if (strcmp(request->headers[i].name, name) == 0) {
                existing = &request->headers[i];
                break;
            }
        }
        if (existing != NULL) {
            size_t first_length = strlen(existing->value);
            size_t second_length = strlen(value);
            existing->value = xrealloc(existing->value, first_length + 2 + second_length + 1);
            memcpy(existing->value + first_length, ", ", 2);
            memcpy(existing->value + first_length + 2, value, second_length + 1);
            free(name);
            free(value);
        } else {
            request->headers[request->header_count].name = name;
            request->headers[request->header_count].value = value;
            request->header_count++;
        }
    }
}

ReadResult request_read(Reader *in, Request *request, int *status) {
    memset(request, 0, sizeof *request);
    char line[MAX_LINE + 1];
    ReadResult result;
    // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    do {
        result = read_line(in, line, status);
    } while (result == READ_OK && line[0] == '\0');
    if (result != READ_OK) {
        return result;
    }

    char *parts[3];
    if (!split_request_line(line, parts)) {
        return bad(status, 400);
    }
    if (strcmp(parts[2], "HTTP/1.1") != 0 && strcmp(parts[2], "HTTP/1.0") != 0) {
        return bad(status, 505);
    }
    request->method = xstrndup(parts[0], strlen(parts[0]));
    request->target = xstrndup(parts[1], strlen(parts[1]));
    request->version = xstrndup(parts[2], strlen(parts[2]));

    result = read_headers(in, request, status);
    if (result == READ_OK) {
        result = read_body(in, request, status);
    }
    if (result != READ_OK) {
        request_free(request);
    }
    return result;
}

void request_free(Request *request) {
    free(request->method);
    free(request->target);
    free(request->version);
    for (size_t i = 0; i < request->header_count; i++) {
        free(request->headers[i].name);
        free(request->headers[i].value);
    }
    free(request->body);
    memset(request, 0, sizeof *request);
}

const char *request_header(const Request *request, const char *name) {
    for (size_t i = 0; i < request->header_count; i++) {
        if (ascii_equals_ignore_case(request->headers[i].name, name)) {
            return request->headers[i].value;
        }
    }
    return NULL;
}

size_t request_path_length(const Request *request) {
    return strcspn(request->target, "?");
}

bool request_keep_alive(const Request *request) {
    const char *connection = request_header(request, "Connection");
    char *tokens = xstrndup(connection == NULL ? "" : connection, connection == NULL ? 0 : strlen(connection));
    ascii_lower(tokens);
    bool keep_alive = strcmp(request->version, "HTTP/1.0") == 0
            ? strstr(tokens, "keep-alive") != NULL
            : strstr(tokens, "close") == NULL;
    free(tokens);
    return keep_alive;
}
