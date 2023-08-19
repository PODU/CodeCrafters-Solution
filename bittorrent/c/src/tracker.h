/* Asks an HTTP tracker which peers have the torrent. */
#ifndef BITTORRENT_TRACKER_H
#define BITTORRENT_TRACKER_H

#include <stdbool.h>
#include <stddef.h>

#include "sha1.h"

typedef struct {
    char host[64];  /* dotted IPv4 from the tracker, or whatever the user typed */
    int port;
} PeerAddress;

typedef struct {
    PeerAddress *items;
    size_t count;
} PeerList;

bool tracker_peers(const char *tracker_url, const unsigned char info_hash[SHA1_LENGTH],
                   long long bytes_left, PeerList *peers);

void peer_list_free(PeerList *peers);

#endif
