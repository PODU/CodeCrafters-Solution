#ifndef COMMITS_H
#define COMMITS_H

#include <stddef.h>

#include "repository.h"

/* Writes a commit object: headers, a blank line, then the message. */
void commit_write(const Repository *repo, const char *tree, const char *const *parents, size_t parent_count,
                  const char *message, char hex[41]);

/* The tree a commit points to, from its first line: "tree <hash>". */
void commit_tree_of(const Repository *repo, const char *commit_hex, char tree_hex[41]);

#endif
