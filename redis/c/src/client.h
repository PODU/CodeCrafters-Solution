#ifndef REDIS_CLIENT_H
#define REDIS_CLIENT_H

#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#include "resp.h"
#include "util.h"

typedef struct {
    Str key;
    int64_t version;
} Watch;

/*
 * Everything we track about one connection. Apart from fd and the write lock,
 * every field is only touched while holding the global lock.
 *
 * Clients are reference counted: the connection's own thread holds one
 * reference, and so does every pub/sub channel and the replica list while the
 * client is in them. Retain and release only while holding the global lock.
 */
typedef struct Client {
    int fd; /* -1 for internal work like replaying the AOF, where nobody's listening */
    int refs;
    pthread_mutex_t write_lock; /* other threads write here too: PUBLISH, propagation */

    bool authenticated;
    Str username;

    /* Commands waiting for EXEC, while in_multi. */
    bool in_multi;
    bool transaction_rejected;
    Cmd *queued;
    size_t nqueued, capqueued;

    Watch *watched;
    size_t nwatched, capwatched;

    Str *channels; /* in the order they were subscribed to */
    size_t nchannels, capchannels;

    /* For a replica connected to us: how far into our stream it says it has got. */
    int64_t acked_offset;
} Client;

Client *client_new(int fd, bool authenticated);
void client_retain(Client *c);
/* Frees the client (and closes its socket) once nobody refers to it any more. */
void client_release(Client *c);

/* Writes all of it, or gives up quietly: the reading side notices broken connections. */
void client_send(Client *c, const char *data, size_t len);

void client_clear_queue(Client *c);
void client_clear_watches(Client *c);

#endif
