/*
 * Bencode, the format torrent files and trackers use. A decoded value is one of:
 *   strings      -> raw bytes (they're often binary, like piece hashes)
 *   integers     -> long long
 *   lists        -> an array of values
 *   dictionaries -> entries kept sorted by their raw key bytes
 *
 * Dictionaries stay sorted, so re-encoding gives back the exact bytes. The
 * info hash depends on that.
 */
#ifndef BITTORRENT_BENCODE_H
#define BITTORRENT_BENCODE_H

#include <stdbool.h>
#include <stddef.h>

#include "util.h"

typedef enum {
    BENCODE_STRING,
    BENCODE_INTEGER,
    BENCODE_LIST,
    BENCODE_DICTIONARY,
} BencodeType;

typedef struct Bencode Bencode;

typedef struct {
    unsigned char *key;
    size_t key_length;
    Bencode *value;
} BencodeEntry;

struct Bencode {
    BencodeType type;
    long long integer;       /* BENCODE_INTEGER */
    unsigned char *bytes;    /* BENCODE_STRING (also NUL-terminated, for convenience) */
    size_t length;
    Bencode **items;         /* BENCODE_LIST */
    size_t item_count;
    size_t item_capacity;
    BencodeEntry *entries;   /* BENCODE_DICTIONARY, sorted by key */
    size_t entry_count;
    size_t entry_capacity;
};

/** Decodes exactly one value that fills all of `data`. NULL (with last_error()) if it isn't one. */
Bencode *bencode_decode(const unsigned char *data, size_t length);

/** Decodes one value from the start and reports where it ended. Some messages have raw bytes after it. */
Bencode *bencode_decode_prefix(const unsigned char *data, size_t length, size_t *end);

void bencode_encode(const Bencode *value, Buffer *out);
void bencode_free(Bencode *value);

Bencode *bencode_new_string(const void *bytes, size_t length);
Bencode *bencode_new_integer(long long value);
Bencode *bencode_new_list(void);
Bencode *bencode_new_dictionary(void);
void bencode_list_add(Bencode *list, Bencode *item);
/** Adds or replaces a key, keeping the entries sorted. The dictionary takes ownership of `value`. */
void bencode_put(Bencode *dictionary, const void *key, size_t key_length, Bencode *value);

/** The value under a text key, or NULL if `dictionary` isn't a dictionary or has no such key. */
const Bencode *bencode_get(const Bencode *dictionary, const char *key);
/** Like bencode_get, but also NULL unless the value has the given type. */
const Bencode *bencode_get_typed(const Bencode *dictionary, const char *key, BencodeType type);

#endif
