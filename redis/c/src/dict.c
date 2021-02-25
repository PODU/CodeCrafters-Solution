#include "dict.h"

#include <stdlib.h>
#include <string.h>

#include "util.h"

static uint64_t hash_bytes(const char *key, size_t len) {
    uint64_t h = 14695981039346656037ULL; // FNV-1a
    for (size_t i = 0; i < len; i++) {
        h ^= (unsigned char)key[i];
        h *= 1099511628211ULL;
    }
    return h;
}

void dict_init(Dict *d) {
    d->nbuckets = 16;
    d->buckets = xcalloc(d->nbuckets, sizeof(DictEntry *));
    d->size = 0;
}

void dict_clear(Dict *d) {
    for (size_t i = 0; i < d->nbuckets; i++) {
        DictEntry *e = d->buckets[i];
        while (e != NULL) {
            DictEntry *next = e->next;
            free(e);
            e = next;
        }
        d->buckets[i] = NULL;
    }
    d->size = 0;
}

DictEntry *dict_find(const Dict *d, const char *key, size_t len) {
    uint64_t h = hash_bytes(key, len);
    for (DictEntry *e = d->buckets[h & (d->nbuckets - 1)]; e != NULL; e = e->next) {
        if (e->hash == h && e->klen == len && (len == 0 || memcmp(e->key, key, len) == 0)) {
            return e;
        }
    }
    return NULL;
}

static void grow(Dict *d) {
    size_t nbuckets = d->nbuckets * 2;
    DictEntry **buckets = xcalloc(nbuckets, sizeof(DictEntry *));
    for (size_t i = 0; i < d->nbuckets; i++) {
        DictEntry *e = d->buckets[i];
        while (e != NULL) {
            DictEntry *next = e->next;
            size_t slot = e->hash & (nbuckets - 1);
            e->next = buckets[slot];
            buckets[slot] = e;
            e = next;
        }
    }
    free(d->buckets);
    d->buckets = buckets;
    d->nbuckets = nbuckets;
}

DictEntry *dict_add(Dict *d, const char *key, size_t len, bool *created) {
    DictEntry *e = dict_find(d, key, len);
    if (e != NULL) {
        if (created) {
            *created = false;
        }
        return e;
    }
    if (d->size >= d->nbuckets) {
        grow(d);
    }
    e = xmalloc(sizeof(DictEntry) + len + 1);
    e->hash = hash_bytes(key, len);
    e->val = NULL;
    e->num.i = 0;
    e->klen = len;
    if (len > 0) {
        memcpy(e->key, key, len);
    }
    e->key[len] = '\0';
    size_t slot = e->hash & (d->nbuckets - 1);
    e->next = d->buckets[slot];
    d->buckets[slot] = e;
    d->size++;
    if (created) {
        *created = true;
    }
    return e;
}

bool dict_remove(Dict *d, const char *key, size_t len) {
    uint64_t h = hash_bytes(key, len);
    DictEntry **link = &d->buckets[h & (d->nbuckets - 1)];
    while (*link != NULL) {
        DictEntry *e = *link;
        if (e->hash == h && e->klen == len && (len == 0 || memcmp(e->key, key, len) == 0)) {
            *link = e->next;
            free(e);
            d->size--;
            return true;
        }
        link = &e->next;
    }
    return false;
}

void dict_iter_init(DictIter *it, const Dict *d) {
    it->dict = d;
    it->bucket = 0;
    it->next = NULL;
}

DictEntry *dict_iter_next(DictIter *it) {
    while (it->next == NULL) {
        if (it->bucket >= it->dict->nbuckets) {
            return NULL;
        }
        it->next = it->dict->buckets[it->bucket++];
    }
    DictEntry *e = it->next;
    it->next = e->next;
    return e;
}
