#include "repository.h"

#include <errno.h>
#include <fcntl.h>
#include <openssl/sha.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#ifndef O_BINARY
#define O_BINARY 0
#endif

void repo_open(Repository *repo, const char *work_tree) {
    repo->work_tree = xstrdup(work_tree);
    repo->git_dir = path_join(work_tree, ".git");
}

void repo_init(const Repository *repo, const char *branch) {
    static const char *const dirs[] = {"objects", "refs/heads", "refs/tags"};
    for (size_t i = 0; i < sizeof dirs / sizeof dirs[0]; i++) {
        char *dir = path_join(repo->git_dir, dirs[i]);
        make_dirs(dir);
        free(dir);
    }
    Buf head = BUF_INIT;
    buf_printf(&head, "ref: refs/heads/%s\n", branch);
    char *path = path_join(repo->git_dir, "HEAD");
    write_file(path, head.data, head.len);
    free(path);
    buf_free(&head);
}

static void with_header(const char *type, const void *content, size_t len, Buf *out) {
    buf_printf(out, "%s %zu", type, len);
    buf_append(out, "", 1); /* the NUL between header and content */
    buf_append(out, content, len);
}

void hash_object(const char *type, const void *content, size_t len, char hex[41]) {
    Buf stored = BUF_INIT;
    with_header(type, content, len, &stored);
    unsigned char raw[SHA_DIGEST_LENGTH];
    SHA1(stored.data, stored.len, raw);
    to_hex(raw, hex);
    buf_free(&stored);
}

/* The first two hex digits become a directory, so no one directory ends up with millions of files. */
static char *object_path(const Repository *repo, const char *hex) {
    char directory[3] = {hex[0], hex[1], '\0'};
    char *objects = path_join(repo->git_dir, "objects");
    char *dir = path_join(objects, directory);
    char *path = path_join(dir, hex + 2);
    free(objects);
    free(dir);
    return path;
}

void repo_write(const Repository *repo, const char *type, const void *content, size_t len, char hex[41]) {
    Buf stored = BUF_INIT;
    with_header(type, content, len, &stored);
    unsigned char raw[SHA_DIGEST_LENGTH];
    SHA1(stored.data, stored.len, raw);
    to_hex(raw, hex);

    char *path = object_path(repo, hex);
    struct stat info;
    if (stat(path, &info) != 0) {
        uLongf compressed_len = compressBound(stored.len);
        unsigned char *compressed = xmalloc(compressed_len);
        if (compress(compressed, &compressed_len, stored.data, stored.len) != Z_OK) die("zlib failed to compress");

        char *dir = xstrdup(path);
        dir[strlen(dir) - 39] = '\0'; /* cut "/<38 hex digits>" */
        make_dirs(dir);

        /* Write somewhere else first and move it into place, so a crash can't leave half an object behind. */
        Buf temporary = BUF_INIT;
        buf_printf(&temporary, "%s/tmp_obj_%ld_%s", dir, (long)getpid(), hex + 2);
        int fd = open((char *)temporary.data, O_WRONLY | O_CREAT | O_EXCL | O_BINARY, 0444);
        if (fd < 0) die("can't create %s: %s", temporary.data, strerror(errno));
        if (write(fd, compressed, compressed_len) != (ssize_t)compressed_len || close(fd) != 0) {
            die("can't write %s", temporary.data);
        }
        if (rename((char *)temporary.data, path) != 0) die("can't create %s: %s", path, strerror(errno));

        buf_free(&temporary);
        free(dir);
        free(compressed);
    }
    free(path);
    buf_free(&stored);
}

static void inflate_all(const unsigned char *data, size_t len, Buf *out, const char *hex) {
    z_stream stream;
    memset(&stream, 0, sizeof stream);
    if (inflateInit(&stream) != Z_OK) die("zlib failed to start");
    stream.next_in = (unsigned char *)data;
    stream.avail_in = (uInt)len;
    unsigned char chunk[65536];
    int status;
    do {
        stream.next_out = chunk;
        stream.avail_out = sizeof chunk;
        status = inflate(&stream, Z_NO_FLUSH);
        if (status != Z_OK && status != Z_STREAM_END) die("object %s is corrupt", hex);
        buf_append(out, chunk, sizeof chunk - stream.avail_out);
        if (status == Z_OK && stream.avail_in == 0 && stream.avail_out != 0) die("object %s is truncated", hex);
    } while (status != Z_STREAM_END);
    inflateEnd(&stream);
}

int repo_read(const Repository *repo, const char *hex, GitObject *object) {
    if (strlen(hex) != 40) return -1;
    char *path = object_path(repo, hex);
    Buf file = BUF_INIT;
    int found = read_file(path, &file) == 0;
    free(path);
    if (!found) {
        buf_free(&file);
        return -1;
    }

    Buf stored = BUF_INIT;
    inflate_all(file.data, file.len, &stored, hex);
    buf_free(&file);

    unsigned char *nul = memchr(stored.data, '\0', stored.len);
    unsigned char *space = memchr(stored.data, ' ', stored.len);
    if (!nul || !space || space > nul || (size_t)(space - stored.data) >= sizeof object->type) {
        die("object %s has a bad header", hex);
    }
    memcpy(object->type, stored.data, (size_t)(space - stored.data));
    object->type[space - stored.data] = '\0';

    size_t header_len = (size_t)(nul - stored.data) + 1;
    object->content = (Buf)BUF_INIT;
    buf_append(&object->content, stored.data + header_len, stored.len - header_len);
    buf_free(&stored);
    return 0;
}

void repo_read_or_die(const Repository *repo, const char *hex, GitObject *object) {
    if (repo_read(repo, hex, object) != 0) die("Not a valid object name %s", hex);
}

void repo_write_ref(const Repository *repo, const char *name, const char *hex) {
    char *path = path_join(repo->git_dir, name);
    char *dir = xstrdup(path);
    *strrchr(dir, '/') = '\0';
    make_dirs(dir);
    Buf line = BUF_INIT;
    buf_printf(&line, "%s\n", hex);
    write_file(path, line.data, line.len);
    buf_free(&line);
    free(dir);
    free(path);
}
