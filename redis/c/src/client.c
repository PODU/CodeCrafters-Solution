#include "client.h"

#include <errno.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

Client *client_new(int fd, bool authenticated) {
    Client *c = xcalloc(1, sizeof(Client));
    c->fd = fd;
    c->refs = 1;
    pthread_mutex_init(&c->write_lock, NULL);
    c->authenticated = authenticated;
    c->username = str_cstr("default");
    return c;
}

void client_retain(Client *c) {
    c->refs++;
}

void client_clear_queue(Client *c) {
    for (size_t i = 0; i < c->nqueued; i++) {
        cmd_free(&c->queued[i]);
    }
    free(c->queued);
    c->queued = NULL;
    c->nqueued = c->capqueued = 0;
    c->in_multi = false;
}

void client_clear_watches(Client *c) {
    for (size_t i = 0; i < c->nwatched; i++) {
        str_free(&c->watched[i].key);
    }
    free(c->watched);
    c->watched = NULL;
    c->nwatched = c->capwatched = 0;
}

void client_release(Client *c) {
    if (--c->refs > 0) {
        return;
    }
    if (c->fd >= 0) {
        close(c->fd);
    }
    client_clear_queue(c);
    client_clear_watches(c);
    for (size_t i = 0; i < c->nchannels; i++) {
        str_free(&c->channels[i]);
    }
    free(c->channels);
    str_free(&c->username);
    pthread_mutex_destroy(&c->write_lock);
    free(c);
}

void client_send(Client *c, const char *data, size_t len) {
    if (c->fd < 0 || len == 0) {
        return;
    }
    pthread_mutex_lock(&c->write_lock);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(c->fd, data + sent, len - sent, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        sent += (size_t)n;
    }
    pthread_mutex_unlock(&c->write_lock);
}
