/*
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 */
#ifndef HTTP_SERVER_ROUTES_H
#define HTTP_SERVER_ROUTES_H

#include <stdbool.h>

#include "request.h"
#include "response.h"

typedef struct {
    char *directory; /* absolute and normalized; NULL when --directory wasn't given */
} Routes;

void routes_init(Routes *routes, const char *directory);

/** Fills in the response. Returns false, with errno set and no body, if reading or writing a file failed. */
bool routes_handle(const Routes *routes, const Request *request, Response *response);

/**
 * Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
 * A q of 0 means "not this one".
 */
bool routes_accepts_gzip(const Request *request);

#endif
