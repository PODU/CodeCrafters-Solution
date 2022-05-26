#ifndef PACKFILE_H
#define PACKFILE_H

#include <stddef.h>

#include "repository.h"

/*
 * Unpacks a packfile into loose objects, and returns how many there were.
 * A pack is "PACK", a version, an object count, then the objects. Each one is
 * either a whole object, or a delta: a recipe for building it from another
 * object in the pack. See https://git-scm.com/docs/gitformat-pack
 */
size_t pack_unpack(const unsigned char *pack, size_t len, const Repository *repo);

/* Builds an object from a base and a delta. */
void apply_delta(const Buf *base, const Buf *delta, Buf *result);

#endif
