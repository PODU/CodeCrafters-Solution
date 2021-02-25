#ifndef REDIS_DICT_H
#define REDIS_DICT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * A hash map from byte strings to whatever the caller likes. Entries are
 * allocated one by one and never move, so pointers to an entry's key stay
 * valid until that entry is removed.
 */
typedef struct DictEntry {
    struct DictEntry *next;
    uint64_t hash;
    void *val;
    union {
        int64_t i;
        double d;
    } num;
    size_t klen;
    char key[]; /* klen bytes plus a NUL */
} DictEntry;

typedef struct {
    DictEntry **buckets;
    size_t nbuckets;
    size_t size;
} Dict;

typedef struct {
    const Dict *dict;
    size_t bucket;
    DictEntry *next;
} DictIter;

void dict_init(Dict *d);
/* Frees every entry. The values are the caller's business, so free them first. */
void dict_clear(Dict *d);
DictEntry *dict_find(const Dict *d, const char *key, size_t len);
/* Finds the entry, or adds one with a NULL value and a zero number. */
DictEntry *dict_add(Dict *d, const char *key, size_t len, bool *created);
/* Removes and frees the entry (not its value). False if it wasn't there. */
bool dict_remove(Dict *d, const char *key, size_t len);

/* Don't add or remove entries while iterating. */
void dict_iter_init(DictIter *it, const Dict *d);
DictEntry *dict_iter_next(DictIter *it);

#endif
