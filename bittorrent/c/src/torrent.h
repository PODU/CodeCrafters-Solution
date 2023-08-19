/*
 * What we need to know about a single-file torrent, whether it came from a
 * .torrent file or a magnet link.
 */
#ifndef BITTORRENT_TORRENT_H
#define BITTORRENT_TORRENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>

#include "bencode.h"
#include "sha1.h"

typedef struct {
    char *tracker_url;                       /* NULL if we don't know one */
    unsigned char info_hash[SHA1_LENGTH];
    long long length;
    int piece_length;
    unsigned char *piece_hashes;             /* piece_count hashes of SHA1_LENGTH bytes each */
    size_t piece_count;
} Torrent;

bool torrent_from_file(const char *path, Torrent *torrent);

/** For magnet links, where the info dictionary arrives from a peer instead of a file. */
bool torrent_from_info(const char *tracker_url, const Bencode *info,
                       const unsigned char info_hash[SHA1_LENGTH], Torrent *torrent);

/** Every piece is piece_length long except the last, which gets whatever is left over. */
int torrent_piece_size(const Torrent *torrent, size_t index);

const unsigned char *torrent_piece_hash(const Torrent *torrent, size_t index);

void torrent_describe(const Torrent *torrent, FILE *out);

void torrent_free(Torrent *torrent);

#endif
