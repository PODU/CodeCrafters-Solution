/*
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 */
#ifndef SQLITE_BTREE_H
#define SQLITE_BTREE_H

#include <stddef.h>
#include <stdint.h>

#include "database.h"
#include "values.h"

/** Gets each row's payload, which is only valid during the call. */
typedef void (*RowVisitor)(int64_t rowid, const unsigned char *payload, size_t size, void *context);

typedef struct {
    int64_t *items;
    size_t count;
    size_t capacity;
} RowidList;

/** Visits every row of a table, in rowid order. */
void btree_scan_table(Database *database, uint32_t root_page, RowVisitor visitor, void *context);

/** Counts rows without decoding any of them. */
int64_t btree_count_rows(Database *database, uint32_t root_page);

/** Finds one row by rowid. Returns its payload, which the caller frees, or NULL if there's no such row. */
unsigned char *btree_find_row(Database *database, uint32_t root_page, int64_t rowid, size_t *size);

/**
 * Adds the rowid of every index entry whose first column equals key.
 * Entries are sorted, so whole subtrees that are all too small or all too
 * big get skipped without being read.
 */
void btree_search_index(Database *database, uint32_t root_page, const Value *key, RowidList *rowids);

#endif
