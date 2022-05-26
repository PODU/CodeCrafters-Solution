#ifndef TREES_H
#define TREES_H

#include <stddef.h>

#include "index.h"
#include "repository.h"

#define MODE_DIRECTORY "40000"
#define MODE_FILE "100644"
#define MODE_EXECUTABLE "100755"
#define MODE_SYMLINK "120000"
#define MODE_SUBMODULE "160000"

/* One line of a tree: a name, its mode and the hash of what it points to. */
typedef struct {
    char mode[8];
    char *name;
    char hex[41];
} TreeEntry;

typedef struct {
    TreeEntry *items;
    size_t count;
} TreeEntries;

/* Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators. */
void tree_parse(const unsigned char *content, size_t len, TreeEntries *out);
void tree_entries_free(TreeEntries *entries);

/* What ls-tree calls the object an entry points to: "tree", "commit" or "blob". */
const char *tree_entry_type(const TreeEntry *entry);

/*
 * Snapshots a directory as a tree, writing blobs and subtrees as it goes.
 * Returns 1 and fills `hex`, or 0 for a directory with nothing to store:
 * Git can't record empty directories.
 */
int tree_write(const Repository *repo, const char *directory, char hex[41]);

/* Recreates a tree's files under a directory, and records each one for the index. */
void tree_checkout(const Repository *repo, const char *tree_hex, const char *directory, const char *prefix,
                   IndexEntries *checked_out);

#endif
