#define _POSIX_C_SOURCE 200809L

#include "files.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

bool read_whole_file(const char *path, uint8_t **data, size_t *length) {
    *data = NULL;
    *length = 0;
    struct stat info;
    if (stat(path, &info) != 0 || !S_ISREG(info.st_mode)) return false;

    FILE *file = fopen(path, "rb");
    if (!file) return false;
    size_t capacity = info.st_size > 0 ? (size_t)info.st_size : 1;
    uint8_t *buffer = malloc(capacity);
    size_t used = 0;
    while (buffer) {
        if (used == capacity) { // the file grew since stat()
            uint8_t *grown = realloc(buffer, capacity * 2);
            if (!grown) {
                free(buffer);
                buffer = NULL;
                break;
            }
            buffer = grown;
            capacity *= 2;
        }
        size_t n = fread(buffer + used, 1, capacity - used, file);
        used += n;
        if (n == 0) break;
    }
    bool ok = buffer && !ferror(file);
    fclose(file);
    if (!ok) {
        free(buffer);
        return false;
    }
    *data = buffer;
    *length = used;
    return true;
}

bool make_directories(const char *path) {
    char *copy = strdup(path);
    if (!copy) return false;
    bool ok = true;
    for (char *p = copy + 1; ok; p++) {
        if (*p == '/' || *p == '\0') {
            char saved = *p;
            *p = '\0';
            if (mkdir(copy, 0755) != 0 && errno != EEXIST) ok = false;
            *p = saved;
            if (saved == '\0') break;
        }
    }
    free(copy);
    return ok;
}
