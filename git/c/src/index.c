#include "index.h"

#include <openssl/sha.h>
#include <stdlib.h>
#include <string.h>

void index_add(IndexEntries *entries, const char *path, const char *octal_mode, const char *hex, uint32_t size) {
    if (entries->count == entries->cap) {
        entries->cap = entries->cap ? entries->cap * 2 : 64;
        entries->items = xrealloc(entries->items, entries->cap * sizeof *entries->items);
    }
    IndexEntry *entry = &entries->items[entries->count++];
    entry->path = xstrdup(path);
    entry->mode = (uint32_t)strtoul(octal_mode, NULL, 8);
    memcpy(entry->hex, hex, 41);
    entry->size = size;
}

void index_entries_free(IndexEntries *entries) {
    for (size_t i = 0; i < entries->count; i++) free(entries->items[i].path);
    free(entries->items);
    entries->items = NULL;
    entries->count = entries->cap = 0;
}

static void put32(Buf *out, uint32_t value) {
    unsigned char bytes[4] = {(unsigned char)(value >> 24), (unsigned char)(value >> 16), (unsigned char)(value >> 8),
                              (unsigned char)value};
    buf_append(out, bytes, 4);
}

static int compare_paths(const void *a, const void *b) {
    /* strcmp compares bytes as unsigned char, which is the order git wants. */
    return strcmp(((const IndexEntry *)a)->path, ((const IndexEntry *)b)->path);
}

void index_write(const Repository *repo, IndexEntries *entries) {
    qsort(entries->items, entries->count, sizeof *entries->items, compare_paths);

    Buf out = BUF_INIT;
    buf_append(&out, "DIRC", 4);
    put32(&out, 2);
    put32(&out, (uint32_t)entries->count);

    static const unsigned char zeros[24] = {0};
    for (size_t i = 0; i < entries->count; i++) {
        const IndexEntry *entry = &entries->items[i];
        size_t name_len = strlen(entry->path);
        /* ctime, mtime, device, inode are left at zero. Git sees the stat data
           doesn't match, checks the contents instead, and fills it in. */
        buf_append(&out, zeros, 24);
        put32(&out, entry->mode);
        put32(&out, 0); /* uid */
        put32(&out, 0); /* gid */
        put32(&out, entry->size);
        unsigned char raw[20];
        from_hex(entry->hex, raw);
        buf_append(&out, raw, 20);
        uint16_t flags = (uint16_t)(name_len < 0xFFF ? name_len : 0xFFF);
        unsigned char flag_bytes[2] = {(unsigned char)(flags >> 8), (unsigned char)flags};
        buf_append(&out, flag_bytes, 2);
        buf_append(&out, entry->path, name_len);
        /* Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL. */
        buf_append(&out, zeros, 8 - (62 + name_len) % 8);
    }

    unsigned char checksum[SHA_DIGEST_LENGTH]; /* the file ends with a checksum of everything before it */
    SHA1(out.data, out.len, checksum);
    buf_append(&out, checksum, sizeof checksum);

    char *path = path_join(repo->git_dir, "index");
    write_file(path, out.data, out.len);
    free(path);
    buf_free(&out);
}
