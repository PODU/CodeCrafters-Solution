#ifndef LOX_TABLE_H
#define LOX_TABLE_H

#include "value.h"

/*
 * A hash map from interned names to values. Keys must come from intern(),
 * so they're compared by pointer.
 */
typedef struct {
    const char *key; /* NULL means the slot is empty */
    Value value;
} Entry;

typedef struct {
    Entry *entries;
    int count;
    int capacity;
} Table;

void table_init(Table *table);
bool table_get(const Table *table, const char *key, Value *out);
bool table_has(const Table *table, const char *key);
void table_set(Table *table, const char *key, Value value);

#endif
