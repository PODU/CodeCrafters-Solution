#ifndef REDIS_DB_H
#define REDIS_DB_H

#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#include "dict.h"
#include "util.h"
#include "zset.h"

/*
 * The keyspace. Like real Redis, only one command runs at a time: callers hold
 * g_lock. Blocking commands wait on g_cond, and every change broadcasts it so
 * that they can check again.
 */
extern pthread_mutex_t g_lock;
extern pthread_cond_t g_cond;

typedef enum { VT_STRING, VT_LIST, VT_ZSET, VT_STREAM } ValueType;

/* A double-ended queue of strings, kept as a ring buffer. */
typedef struct {
    Str *items;
    size_t head, len, cap;
} List;

typedef struct {
    uint64_t ms;
    uint64_t seq;
} StreamId;

typedef struct {
    StreamId id;
    int nfields;
    Str *fields;
} StreamEntry;

typedef struct {
    StreamEntry *entries;
    size_t len, cap;
    StreamId last;
} Stream;

typedef struct {
    ValueType type;
    bool has_expiry;
    int64_t expires_at; /* ms since the epoch */
    union {
        Str str;
        List list;
        ZSet zset;
        Stream stream;
    };
} Value;

void db_init(void);

/* The value, or NULL if the key is missing or has expired. */
Value *db_get(const Str *key);
/* Same, but sets *wrong_type (and returns NULL) when the key holds some other kind of value. */
Value *db_get_typed(const Str *key, ValueType type, bool *wrong_type);
/* Stores a fresh, empty value of this type, replacing any old one but keeping its expiry. */
Value *db_put(const Str *key, ValueType type);
/* Stores a string, taking ownership of it. Keeps any expiry. */
void db_put_string(const Str *key, Str value);
void db_set_expiry(const Str *key, bool has_expiry, int64_t expires_at);
bool db_remove(const Str *key);
/* Call after changing a value in place, like pushing onto a list. */
void db_touch(const Str *key);
int64_t db_version(const Str *key);
/* Wakes every blocked command so it can look again. */
void db_notify(void);
/* Waits on g_cond until woken or until the deadline (ms since the epoch; negative = forever). */
void db_wait(int64_t deadline);

/* For KEYS: the live keys, as pointers into the keyspace. Valid until the next change. */
typedef struct {
    const char *key;
    size_t len;
} KeyRef;
KeyRef *db_live_keys(size_t *count);
const char *db_type_name(const Str *key);

void list_push_back(List *l, Str s);
void list_push_front(List *l, Str s);
Str *list_at(const List *l, size_t i);
Str list_pop_front(List *l);

#endif
