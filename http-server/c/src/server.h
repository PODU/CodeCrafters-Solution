/*
 * Accepts TCP connections and serves HTTP requests on them, one thread per connection.
 */
#ifndef HTTP_SERVER_SERVER_H
#define HTTP_SERVER_SERVER_H

#include "routes.h"

/** Serves forever. Returns only if the listening socket fails, with errno set. */
void server_serve(const Routes *routes, int port);

#endif
