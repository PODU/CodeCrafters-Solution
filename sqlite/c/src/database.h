/*
 * A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html
 */
#ifndef SQLITE_DATABASE_H
#define SQLITE_DATABASE_H

#include <stdint.h>
#include <stdio.h>

#include "page.h"
#include "records.h"

#define DATABASE_CACHE_SIZE 256

/** A row of sqlite_schema: one table, index, view or trigger. Any of the strings can be NULL. */
typedef struct {
    char *type;
    char *name;
    char *table_name;
    uint32_t root_page;
    char *sql;
} SchemaEntry;

typedef struct {
    SchemaEntry *entries;
    size_t count;
} Schema;

typedef struct {
    FILE *file;
    unsigned page_size;
    /** The page size minus the bytes some extensions reserve at the end of each page. */
    unsigned usable_size;
    TextEncoding text_encoding;

    // Lookups by rowid keep coming back to the same few interior pages, so keep
    // the most recently used pages around. Each slot holds a reference to its page.
    Page *cache[DATABASE_CACHE_SIZE];
    uint64_t last_used[DATABASE_CACHE_SIZE];
    uint64_t clock;
} Database;

/** Opens the file, or fails if it can't be read or isn't a database. */
void database_open(Database *database, const char *path);

/** Pages are numbered from 1. Give the page back with page_release. */
Page *database_page(Database *database, uint32_t number);

/** sqlite_schema is an ordinary table whose b-tree is rooted at page 1. */
Schema database_schema(Database *database);

void schema_free(Schema *schema);

void database_close(Database *database);

#endif
