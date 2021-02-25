#include "db.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER; /* uses CLOCK_REALTIME, like now_ms() */

static Dict keyspace; /* key -> Value* */
static Dict versions; /* key -> version in num.i; bumped on every change, for WATCH */

void db_init(void) {
    dict_init(&keyspace);
    dict_init(&versions);
}

static void list_grow(List *l) {
    size_t cap = l->cap ? l->cap * 2 : 8;
    Str *items = xmalloc(cap * sizeof(Str));
    for (size_t i = 0; i < l->len; i++) {
        items[i] = l->items[(l->head + i) % l->cap];
    }
    free(l->items);
    l->items = items;
    l->head = 0;
    l->cap = cap;
}

void list_push_back(List *l, Str s) {
    if (l->len == l->cap) {
        list_grow(l);
    }
    l->items[(l->head + l->len) % l->cap] = s;
    l->len++;
}

void list_push_front(List *l, Str s) {
    if (l->len == l->cap) {
        list_grow(l);
    }
    l->head = (l->head + l->cap - 1) % l->cap;
    l->items[l->head] = s;
    l->len++;
}

Str *list_at(const List *l, size_t i) {
    return &l->items[(l->head + i) % l->cap];
}

Str list_pop_front(List *l) {
    Str s = l->items[l->head];
    l->head = (l->head + 1) % l->cap;
    l->len--;
    return s;
}

static void value_clear(Value *v) {
    switch (v->type) {
    case VT_STRING:
        str_free(&v->str);
        break;
    case VT_LIST:
        for (size_t i = 0; i < v->list.len; i++) {
            str_free(list_at(&v->list, i));
        }
        free(v->list.items);
        break;
    case VT_ZSET:
        zset_free(&v->zset);
        break;
    case VT_STREAM:
        for (size_t i = 0; i < v->stream.len; i++) {
            StreamEntry *e = &v->stream.entries[i];
            for (int f = 0; f < e->nfields; f++) {
                str_free(&e->fields[f]);
            }
            free(e->fields);
        }
        free(v->stream.entries);
        break;
    }
}

static void value_init(Value *v, ValueType type) {
    v->type = type;
    switch (type) {
    case VT_STRING:
        v->str = str_dup("", 0);
        break;
    case VT_LIST:
        memset(&v->list, 0, sizeof v->list);
        break;
    case VT_ZSET:
        zset_init(&v->zset);
        break;
    case VT_STREAM:
        memset(&v->stream, 0, sizeof v->stream);
        break;
    }
}

static bool expired(const Value *v, int64_t now) {
    return v->has_expiry && v->expires_at <= now;
}

Value *db_get(const Str *key) {
    DictEntry *e = dict_find(&keyspace, key->p, key->len);
    if (e == NULL) {
        return NULL;
    }
    Value *v = e->val;
    if (expired(v, now_ms())) {
        value_clear(v);
        free(v);
        dict_remove(&keyspace, key->p, key->len);
        return NULL;
    }
    return v;
}

Value *db_get_typed(const Str *key, ValueType type, bool *wrong_type) {
    Value *v = db_get(key);
    *wrong_type = v != NULL && v->type != type;
    return *wrong_type ? NULL : v;
}

Value *db_put(const Str *key, ValueType type) {
    Value *v = db_get(key); // drops an expired value first, so its expiry doesn't linger
    if (v != NULL) {
        value_clear(v);
    } else {
        v = xcalloc(1, sizeof(Value));
        dict_add(&keyspace, key->p, key->len, NULL)->val = v;
    }
    value_init(v, type);
    db_touch(key);
    return v;
}

void db_put_string(const Str *key, Str value) {
    Value *v = db_put(key, VT_STRING);
    str_free(&v->str);
    v->str = value;
}

void db_set_expiry(const Str *key, bool has_expiry, int64_t expires_at) {
    DictEntry *e = dict_find(&keyspace, key->p, key->len);
    if (e != NULL) {
        Value *v = e->val;
        v->has_expiry = has_expiry;
        v->expires_at = expires_at;
    }
}

bool db_remove(const Str *key) {
    Value *v = db_get(key);
    if (v == NULL) {
        return false;
    }
    value_clear(v);
    free(v);
    dict_remove(&keyspace, key->p, key->len);
    db_touch(key);
    return true;
}

void db_touch(const Str *key) {
    dict_add(&versions, key->p, key->len, NULL)->num.i++;
    db_notify();
}

int64_t db_version(const Str *key) {
    DictEntry *e = dict_find(&versions, key->p, key->len);
    return e != NULL ? e->num.i : 0;
}

void db_notify(void) {
    pthread_cond_broadcast(&g_cond);
}

void db_wait(int64_t deadline) {
    if (deadline < 0) {
        pthread_cond_wait(&g_cond, &g_lock);
        return;
    }
    struct timespec ts;
    ts.tv_sec = (time_t)(deadline / 1000);
    ts.tv_nsec = (long)(deadline % 1000) * 1000000L;
    pthread_cond_timedwait(&g_cond, &g_lock, &ts);
}

KeyRef *db_live_keys(size_t *count) {
    KeyRef *keys = xmalloc((keyspace.size + 1) * sizeof(KeyRef));
    size_t n = 0;
    int64_t now = now_ms();
    DictIter it;
    dict_iter_init(&it, &keyspace);
    for (DictEntry *e; (e = dict_iter_next(&it)) != NULL;) {
        if (!expired(e->val, now)) {
            keys[n].key = e->key;
            keys[n].len = e->klen;
            n++;
        }
    }
    *count = n;
    return keys;
}

const char *db_type_name(const Str *key) {
    Value *v = db_get(key);
    if (v == NULL) {
        return "none";
    }
    switch (v->type) {
    case VT_STRING:
        return "string";
    case VT_LIST:
        return "list";
    case VT_ZSET:
        return "zset";
    case VT_STREAM:
        return "stream";
    }
    return "unknown";
}
