#include "trees.h"

#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

void tree_parse(const unsigned char *content, size_t len, TreeEntries *out) {
    size_t cap = 16;
    out->items = xmalloc(cap * sizeof *out->items);
    out->count = 0;
    size_t position = 0;
    while (position < len) {
        const unsigned char *space = memchr(content + position, ' ', len - position);
        const unsigned char *nul = space ? memchr(space, '\0', len - (size_t)(space - content)) : NULL;
        if (!nul || (size_t)(nul - content) + 21 > len || (size_t)(space - content) - position >= 8) {
            die("malformed tree object");
        }
        if (out->count == cap) {
            cap *= 2;
            out->items = xrealloc(out->items, cap * sizeof *out->items);
        }
        TreeEntry *entry = &out->items[out->count++];
        size_t mode_len = (size_t)(space - content) - position;
        memcpy(entry->mode, content + position, mode_len);
        entry->mode[mode_len] = '\0';
        entry->name = xstrdup((const char *)space + 1);
        to_hex(nul + 1, entry->hex);
        position = (size_t)(nul - content) + 21;
    }
}

void tree_entries_free(TreeEntries *entries) {
    for (size_t i = 0; i < entries->count; i++) free(entries->items[i].name);
    free(entries->items);
    entries->items = NULL;
    entries->count = 0;
}

static int is_tree(const TreeEntry *entry) {
    return strcmp(entry->mode, MODE_DIRECTORY) == 0;
}

const char *tree_entry_type(const TreeEntry *entry) {
    if (is_tree(entry)) return "tree";
    return strcmp(entry->mode, MODE_SUBMODULE) == 0 ? "commit" : "blob";
}

/*
 * Git sorts by name, but compares a directory as if its name ended in "/".
 * So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
 */
static int compare_entries(const void *a, const void *b) {
    const TreeEntry *x = a, *y = b;
    size_t lx = strlen(x->name), ly = strlen(y->name);
    size_t common = lx < ly ? lx : ly;
    int order = memcmp(x->name, y->name, common);
    if (order != 0) return order;
    unsigned char cx = lx > common ? (unsigned char)x->name[common] : (is_tree(x) ? '/' : '\0');
    unsigned char cy = ly > common ? (unsigned char)y->name[common] : (is_tree(y) ? '/' : '\0');
    return (int)cx - (int)cy;
}

static void add_entry(TreeEntries *entries, size_t *cap, const char *mode, const char *name, const char *hex) {
    if (entries->count == *cap) {
        *cap = *cap ? *cap * 2 : 16;
        entries->items = xrealloc(entries->items, *cap * sizeof *entries->items);
    }
    TreeEntry *entry = &entries->items[entries->count++];
    snprintf(entry->mode, sizeof entry->mode, "%s", mode);
    entry->name = xstrdup(name);
    memcpy(entry->hex, hex, 41);
}

static int is_executable(const struct stat *info) {
#ifdef _WIN32
    (void)info;
    return 0; /* Windows has no execute bit, and git ignores it there too */
#else
    return (info->st_mode & S_IXUSR) != 0;
#endif
}

int tree_write(const Repository *repo, const char *directory, char hex[41]) {
    DIR *dir = opendir(directory);
    if (!dir) die("can't read directory %s: %s", directory, strerror(errno));

    TreeEntries entries = {NULL, 0};
    size_t cap = 0;
    struct dirent *child;
    while ((child = readdir(dir)) != NULL) {
        const char *name = child->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0 || strcmp(name, ".git") == 0) continue;
        char *path = path_join(directory, name);
        struct stat info;
        char child_hex[41];
#ifdef _WIN32
        if (stat(path, &info) != 0) die("can't stat %s", path);
#else
        if (lstat(path, &info) != 0) die("can't stat %s", path);
        if (S_ISLNK(info.st_mode)) {
            /* A symlink is stored as a blob holding the path it points to. */
            size_t size = 256;
            char *target = NULL;
            ssize_t n;
            for (;;) {
                target = xrealloc(target, size);
                n = readlink(path, target, size);
                if (n < 0) die("can't read link %s", path);
                if ((size_t)n < size) break; /* otherwise it may have been cut short */
                size *= 2;
            }
            repo_write(repo, "blob", target, (size_t)n, child_hex);
            add_entry(&entries, &cap, MODE_SYMLINK, name, child_hex);
            free(target);
            free(path);
            continue;
        }
#endif
        if (S_ISDIR(info.st_mode)) {
            if (tree_write(repo, path, child_hex)) add_entry(&entries, &cap, MODE_DIRECTORY, name, child_hex);
        } else {
            Buf content = BUF_INIT;
            if (read_file(path, &content) != 0) die("can't read %s", path);
            repo_write(repo, "blob", content.data, content.len, child_hex);
            add_entry(&entries, &cap, is_executable(&info) ? MODE_EXECUTABLE : MODE_FILE, name, child_hex);
            buf_free(&content);
        }
        free(path);
    }
    closedir(dir);

    if (entries.count == 0) {
        free(entries.items);
        return 0;
    }
    qsort(entries.items, entries.count, sizeof *entries.items, compare_entries);
    Buf tree = BUF_INIT;
    for (size_t i = 0; i < entries.count; i++) {
        unsigned char raw[20];
        from_hex(entries.items[i].hex, raw);
        buf_printf(&tree, "%s %s", entries.items[i].mode, entries.items[i].name);
        buf_append(&tree, "", 1);
        buf_append(&tree, raw, sizeof raw);
    }
    repo_write(repo, "tree", tree.data, tree.len, hex);
    buf_free(&tree);
    tree_entries_free(&entries);
    return 1;
}

void tree_checkout(const Repository *repo, const char *tree_hex, const char *directory, const char *prefix,
                   IndexEntries *checked_out) {
    make_dirs(directory);
    GitObject tree;
    repo_read_or_die(repo, tree_hex, &tree);
    TreeEntries entries;
    tree_parse(tree.content.data, tree.content.len, &entries);
    buf_free(&tree.content);

    for (size_t i = 0; i < entries.count; i++) {
        const TreeEntry *entry = &entries.items[i];
        char *target = path_join(directory, entry->name);
        Buf path = BUF_INIT;
        buf_printf(&path, "%s%s", prefix, entry->name);

        if (is_tree(entry)) {
            buf_append_str(&path, "/");
            tree_checkout(repo, entry->hex, target, (char *)path.data, checked_out);
        } else if (strcmp(entry->mode, MODE_SUBMODULE) == 0) {
            make_dirs(target); /* a submodule: just leave an empty directory */
            index_add(checked_out, (char *)path.data, entry->mode, entry->hex, 0);
        } else {
            GitObject blob;
            repo_read_or_die(repo, entry->hex, &blob);
#ifndef _WIN32
            if (strcmp(entry->mode, MODE_SYMLINK) == 0) {
                if (symlink((char *)blob.content.data, target) != 0) die("can't create link %s", target);
            } else
#endif
            {
                write_file(target, blob.content.data, blob.content.len);
#ifndef _WIN32
                if (strcmp(entry->mode, MODE_EXECUTABLE) == 0) chmod(target, 0755);
#endif
            }
            index_add(checked_out, (char *)path.data, entry->mode, entry->hex, (uint32_t)blob.content.len);
            buf_free(&blob.content);
        }
        buf_free(&path);
        free(target);
    }
    tree_entries_free(&entries);
}
