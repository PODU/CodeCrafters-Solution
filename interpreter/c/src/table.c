#include "table.h"

#include <stdint.h>

void table_init(Table *table) {
    table->entries = NULL;
    table->count = 0;
    table->capacity = 0;
}

static size_t hash_key(const char *key) {
    uintptr_t bits = (uintptr_t)key;
    return (size_t)((bits >> 3) * 2654435761u);
}

static Entry *find_entry(Entry *entries, int capacity, const char *key) {
    size_t mask = (size_t)capacity - 1;
    size_t index = hash_key(key) & mask;
    while (entries[index].key != NULL && entries[index].key != key) {
        index = (index + 1) & mask;
    }
    return &entries[index];
}

bool table_get(const Table *table, const char *key, Value *out) {
    if (table->count == 0) {
        return false;
    }
    Entry *entry = find_entry(table->entries, table->capacity, key);
    if (entry->key == NULL) {
        return false;
    }
    if (out != NULL) {
        *out = entry->value;
    }
    return true;
}

bool table_has(const Table *table, const char *key) {
    return table_get(table, key, NULL);
}

static void grow(Table *table) {
    int capacity = table->capacity ? table->capacity * 2 : 8;
    Entry *entries = xcalloc((size_t)capacity, sizeof(Entry));
    for (int i = 0; i < table->capacity; i++) {
        Entry *old = &table->entries[i];
        if (old->key != NULL) {
            *find_entry(entries, capacity, old->key) = *old;
        }
    }
    free(table->entries);
    table->entries = entries;
    table->capacity = capacity;
}

void table_set(Table *table, const char *key, Value value) {
    if ((table->count + 1) * 4 > table->capacity * 3) {
        grow(table);
    }
    Entry *entry = find_entry(table->entries, table->capacity, key);
    if (entry->key == NULL) {
        entry->key = key;
        table->count++;
    }
    entry->value = value;
}
