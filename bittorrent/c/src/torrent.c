#include "torrent.h"

#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

#include "util.h"

static bool read_file(const char *path, Buffer *contents) {
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        set_error("%s: %s", path, strerror(errno));
        return false;
    }
    unsigned char chunk[8192];
    size_t count;
    while ((count = fread(chunk, 1, sizeof chunk, file)) > 0) {
        buffer_append(contents, chunk, count);
    }
    bool failed = ferror(file);
    fclose(file);
    if (failed) {
        set_error("%s: read failed", path);
        return false;
    }
    return true;
}

bool torrent_from_file(const char *path, Torrent *torrent) {
    Buffer contents = { 0 };
    if (!read_file(path, &contents)) {
        buffer_free(&contents);
        return false;
    }
    Bencode *metainfo = bencode_decode(contents.data, contents.length);
    buffer_free(&contents);
    if (metainfo == NULL) {
        return false;
    }

    const Bencode *announce = bencode_get_typed(metainfo, "announce", BENCODE_STRING);
    const Bencode *info = bencode_get_typed(metainfo, "info", BENCODE_DICTIONARY);
    if (announce == NULL || info == NULL) {
        set_error("%s isn't a torrent file: it needs 'announce' and 'info'", path);
        bencode_free(metainfo);
        return false;
    }

    // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    Buffer encoded = { 0 };
    bencode_encode(info, &encoded);
    unsigned char info_hash[SHA1_LENGTH];
    sha1(encoded.data, encoded.length, info_hash);
    buffer_free(&encoded);

    bool ok = torrent_from_info((const char *) announce->bytes, info, info_hash, torrent);
    bencode_free(metainfo);
    return ok;
}

bool torrent_from_info(const char *tracker_url, const Bencode *info,
                       const unsigned char info_hash[SHA1_LENGTH], Torrent *torrent) {
    const Bencode *pieces = bencode_get_typed(info, "pieces", BENCODE_STRING);
    const Bencode *length = bencode_get_typed(info, "length", BENCODE_INTEGER);
    const Bencode *piece_length = bencode_get_typed(info, "piece length", BENCODE_INTEGER);
    if (pieces == NULL || piece_length == NULL) {
        set_error("info dictionary needs 'pieces' and 'piece length'");
        return false;
    }
    if (length == NULL) {
        set_error("only single-file torrents are supported (info has no 'length')");
        return false;
    }
    if (pieces->length % SHA1_LENGTH != 0) {
        set_error("'pieces' isn't a whole number of SHA-1 hashes");
        return false;
    }
    if (piece_length->integer <= 0 || piece_length->integer > INT_MAX || length->integer < 0) {
        set_error("info dictionary has a nonsensical length or piece length");
        return false;
    }

    *torrent = (Torrent) { 0 };
    torrent->tracker_url = tracker_url == NULL ? NULL : xstrdup(tracker_url);
    memcpy(torrent->info_hash, info_hash, SHA1_LENGTH);
    torrent->length = length->integer;
    torrent->piece_length = (int) piece_length->integer;
    torrent->piece_count = pieces->length / SHA1_LENGTH;
    torrent->piece_hashes = xmalloc(pieces->length);
    memcpy(torrent->piece_hashes, pieces->bytes, pieces->length);
    return true;
}

int torrent_piece_size(const Torrent *torrent, size_t index) {
    long long start = (long long) index * torrent->piece_length;
    long long left = torrent->length - start;
    return (int) (left < torrent->piece_length ? left : torrent->piece_length);
}

const unsigned char *torrent_piece_hash(const Torrent *torrent, size_t index) {
    return torrent->piece_hashes + index * SHA1_LENGTH;
}

void torrent_describe(const Torrent *torrent, FILE *out) {
    char hex[2 * SHA1_LENGTH + 1];
    fprintf(out, "Tracker URL: %s\n", torrent->tracker_url == NULL ? "null" : torrent->tracker_url);
    fprintf(out, "Length: %lld\n", torrent->length);
    hex_encode(torrent->info_hash, SHA1_LENGTH, hex);
    fprintf(out, "Info Hash: %s\n", hex);
    fprintf(out, "Piece Length: %d\n", torrent->piece_length);
    fprintf(out, "Piece Hashes:\n");
    for (size_t i = 0; i < torrent->piece_count; i++) {
        hex_encode(torrent_piece_hash(torrent, i), SHA1_LENGTH, hex);
        fprintf(out, "%s\n", hex);
    }
}

void torrent_free(Torrent *torrent) {
    free(torrent->tracker_url);
    free(torrent->piece_hashes);
    *torrent = (Torrent) { 0 };
}
