#ifndef FILES_H
#define FILES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Reads a whole regular file into a malloc'd buffer (which the caller frees).
// Returns false, with *data NULL and *length 0, if there's no such file.
bool read_whole_file(const char *path, uint8_t **data, size_t *length);

// Creates a directory and any missing parents, like `mkdir -p`.
bool make_directories(const char *path);

#endif
