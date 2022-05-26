#ifndef INDEX_H
#define INDEX_H

#include <stddef.h>
#include <stdint.h>

#include "repository.h"

/* One checked-out file. The path uses "/" separators and is relative to the work tree. */
typedef struct {
    char *path;
    uint32_t mode;
    char hex[41];
    uint32_t size;
} IndexEntry;

typedef struct {
    IndexEntry *items;
    size_t count;
    size_t cap;
} IndexEntries;

void index_add(IndexEntries *entries, const char *path, const char *octal_mode, const char *hex, uint32_t size);
void index_entries_free(IndexEntries *entries);

/*
 * Writes .git/index, the staging area, after a checkout. Without it, real git
 * thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
 */
void index_write(const Repository *repo, IndexEntries *entries);

#endif
