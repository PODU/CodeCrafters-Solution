/*
 * Downloads pieces from several peers at once. Pieces sit in a shared queue
 * and each peer gets its own thread that takes the next one. If a peer fails,
 * its piece goes back in the queue for another peer, and that peer is dropped.
 */
#ifndef BITTORRENT_DOWNLOADER_H
#define BITTORRENT_DOWNLOADER_H

#include <stdbool.h>

#include "torrent.h"
#include "tracker.h"

/** Downloads one piece into `output`, which ends up holding just that piece. */
bool download_piece(const Torrent *torrent, const PeerList *peers, bool with_extensions,
                    int index, const char *output);

bool download_all(const Torrent *torrent, const PeerList *peers, bool with_extensions, const char *output);

#endif
