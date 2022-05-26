#ifndef REPOSITORY_H
#define REPOSITORY_H

#include <stddef.h>

#include "util.h"

/*
 * The .git directory, and the object database inside it. Every object is stored
 * as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
 */
typedef struct {
    char *work_tree;
    char *git_dir;
} Repository;

typedef struct {
    char type[8]; /* "blob", "tree", "commit" or "tag" */
    Buf content;
} GitObject;

void repo_open(Repository *repo, const char *work_tree);
void repo_init(const Repository *repo, const char *branch);

/* Stores an object, if it isn't already there, and puts its hash in `hex`. */
void repo_write(const Repository *repo, const char *type, const void *content, size_t len, char hex[41]);

/* Returns 0 and fills `object`, or -1 if there's no such object. Dies if it's corrupt. */
int repo_read(const Repository *repo, const char *hex, GitObject *object);

/* Like repo_read, but a missing object is fatal. */
void repo_read_or_die(const Repository *repo, const char *hex, GitObject *object);

void repo_write_ref(const Repository *repo, const char *name, const char *hex);

/* The hash an object would get, without storing it. */
void hash_object(const char *type, const void *content, size_t len, char hex[41]);

#endif
