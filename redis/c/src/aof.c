/*
 * The append-only file: every write, in the same format clients send it, so it
 * can be replayed after a restart. A manifest next to it says which file is the
 * one currently being written to.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include "commands.h"
#include "config.h"

static int aof_fd = -1;
static bool sync_every_write = false;

bool aof_enabled(void) {
    return aof_fd >= 0;
}

static void make_directories(const char *path) {
    char *copy = str_cstr(path).p;
    for (char *p = copy + 1; *p != '\0'; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(copy, 0755);
            *p = '/';
        }
    }
    mkdir(copy, 0755);
    free(copy);
}

static bool write_file(const char *path, const char *data, size_t len) {
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return false;
    }
    bool ok = fwrite(data, 1, len, f) == len;
    return fclose(f) == 0 && ok;
}

/* Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i */
static char *incremental_file_in(const char *manifest, const char *base_name) {
    char *found = NULL;
    FILE *f = fopen(manifest, "rb");
    if (f != NULL) {
        char line[4096];
        while (fgets(line, sizeof line, f) != NULL) {
            char *words[64];
            int nwords = 0;
            for (char *word = strtok(line, " \t\r\n\v\f"); word != NULL && nwords < 64;
                 word = strtok(NULL, " \t\r\n\v\f")) {
                words[nwords++] = word;
            }
            const char *name = NULL;
            const char *type = NULL;
            for (int i = 0; i + 1 < nwords; i += 2) {
                if (strcmp(words[i], "file") == 0) {
                    name = words[i + 1];
                } else if (strcmp(words[i], "type") == 0) {
                    type = words[i + 1];
                }
            }
            if (type != NULL && name != NULL && strcmp(type, "i") == 0) {
                free(found);
                found = str_cstr(name).p; // if there are several, the last one is the newest
            }
        }
        fclose(f);
    }
    if (found == NULL) {
        size_t n = strlen(base_name) + 16;
        found = xmalloc(n);
        snprintf(found, n, "%s.1.incr.aof", base_name);
    }
    return found;
}

static void replay_from(const char *path, ReplayFn replay) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        return;
    }
    Reader reader;
    reader_init(&reader, fd);
    Cmd cmd;
    // A crash can leave half a command at the end. Everything before it still counts.
    while (reader_command(&reader, &cmd) == 1) {
        if (cmd.argc > 0) {
            replay(&cmd);
        }
        cmd_free(&cmd);
    }
    reader_free(&reader);
    close(fd);
}

int aof_open(ReplayFn replay) {
    const char *base_name = config_get("appendfilename");
    size_t dir_len = strlen(config_get("dir")) + strlen(config_get("appenddirname")) + 2;
    char *directory = xmalloc(dir_len);
    snprintf(directory, dir_len, "%s/%s", config_get("dir"), config_get("appenddirname"));
    size_t manifest_len = dir_len + strlen(base_name) + 16;
    char *manifest = xmalloc(manifest_len);
    snprintf(manifest, manifest_len, "%s/%s.manifest", directory, base_name);

    char *file_name;
    struct stat st;
    bool ok = true;
    if (stat(manifest, &st) == 0) {
        file_name = incremental_file_in(manifest, base_name);
    } else {
        make_directories(directory);
        size_t n = strlen(base_name) + 16;
        file_name = xmalloc(n);
        snprintf(file_name, n, "%s.1.incr.aof", base_name);
        size_t path_len = dir_len + n + 1;
        char *path = xmalloc(path_len);
        snprintf(path, path_len, "%s/%s", directory, file_name);
        Buf text = {0};
        buf_printf(&text, "file %s seq 1 type i\n", file_name);
        ok = write_file(path, "", 0) && write_file(manifest, text.data, text.len);
        buf_free(&text);
        free(path);
    }

    size_t path_len = dir_len + strlen(file_name) + 1;
    char *path = xmalloc(path_len);
    snprintf(path, path_len, "%s/%s", directory, file_name);
    if (stat(path, &st) == 0) {
        replay_from(path, replay);
    }
    aof_fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    const char *fsync_mode = config_get("appendfsync");
    sync_every_write = fsync_mode != NULL && strcasecmp(fsync_mode, "always") == 0;

    free(path);
    free(file_name);
    free(manifest);
    free(directory);
    return ok && aof_fd >= 0 ? 0 : -1;
}

void aof_append(int argc, const Str *argv) {
    Buf encoded = {0};
    resp_command(&encoded, argc, argv);
    size_t written = 0;
    while (written < encoded.len) {
        ssize_t n = write(aof_fd, encoded.data + written, encoded.len - written);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "couldn't write to the append-only file: %s\n", strerror(errno));
            break;
        }
        written += (size_t)n;
    }
    if (sync_every_write) {
        // "always" means it must be on disk before the client hears back.
        fsync(aof_fd);
    }
    buf_free(&encoded);
}
