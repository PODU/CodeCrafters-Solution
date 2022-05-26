#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

#include "clone.h"
#include "commits.h"
#include "repository.h"
#include "trees.h"

static void print_tree(const GitObject *tree, int names_only) {
    TreeEntries entries;
    tree_parse(tree->content.data, tree->content.len, &entries);
    for (size_t i = 0; i < entries.count; i++) {
        const TreeEntry *entry = &entries.items[i];
        if (names_only) {
            printf("%s\n", entry->name);
        } else {
            /* The stored mode for a directory is 40000, but ls-tree pads it to six digits. */
            printf("%06d %s %s\t%s\n", atoi(entry->mode), tree_entry_type(entry), entry->hex, entry->name);
        }
    }
    tree_entries_free(&entries);
}

static void cat_file(const Repository *repo, const char *flag, const char *hex) {
    GitObject object;
    repo_read_or_die(repo, hex, &object);
    if (strcmp(flag, "-t") == 0) {
        printf("%s\n", object.type);
    } else if (strcmp(flag, "-s") == 0) {
        printf("%lu\n", (unsigned long)object.content.len);
    } else if (strcmp(flag, "-p") == 0) {
        if (strcmp(object.type, "tree") == 0) {
            print_tree(&object, 0);
        } else {
            /* No newline of our own: blob contents come out exactly as stored. */
            fwrite(object.content.data, 1, object.content.len, stdout);
        }
    } else {
        die("unknown cat-file option %s", flag);
    }
    buf_free(&object.content);
}

static void hash_object_command(const Repository *repo, int argc, char **argv) {
    const char *path = argv[argc - 1];
    Buf content = BUF_INIT;
    if (read_file(path, &content) != 0) die("could not open '%s' for reading", path);
    char hex[41];
    if (strcmp(argv[2], "-w") == 0) {
        repo_write(repo, "blob", content.data, content.len, hex);
    } else {
        hash_object("blob", content.data, content.len, hex);
    }
    printf("%s\n", hex);
    buf_free(&content);
}

static void ls_tree(const Repository *repo, int argc, char **argv) {
    GitObject tree;
    repo_read_or_die(repo, argv[argc - 1], &tree);
    if (strcmp(tree.type, "tree") != 0) die("not a tree object");
    print_tree(&tree, strcmp(argv[2], "--name-only") == 0);
    buf_free(&tree.content);
}

/* commit-tree <tree> [-p <parent>]... -m <message> */
static void commit_tree_command(const Repository *repo, int argc, char **argv) {
    const char *tree = argv[2];
    const char **parents = xmalloc((size_t)argc * sizeof *parents);
    size_t parent_count = 0;
    Buf message = BUF_INIT;
    buf_append(&message, "", 0);
    for (int i = 3; i < argc; i++) {
        if (i + 1 >= argc) die("%s needs a value", argv[i]);
        if (strcmp(argv[i], "-p") == 0) {
            parents[parent_count++] = argv[++i];
        } else if (strcmp(argv[i], "-m") == 0) {
            /* Several -m flags become separate paragraphs, the way git does it. */
            if (message.len) buf_append_str(&message, "\n\n");
            buf_append_str(&message, argv[++i]);
        }
    }
    char hex[41];
    commit_write(repo, tree, parents, parent_count, (char *)message.data, hex);
    printf("%s\n", hex);
    buf_free(&message);
    free(parents);
}

int main(int argc, char **argv) {
#ifdef _WIN32
    _setmode(_fileno(stdout), _O_BINARY); /* blobs must come out byte for byte */
#endif
    if (argc < 2) {
        fprintf(stderr, "usage: ./your_program.sh <command> [<args>]\n");
        return 1;
    }
    char cwd[4096];
    if (!getcwd(cwd, sizeof cwd)) die("can't find the current directory");
    Repository repo;
    repo_open(&repo, cwd);

    const char *command = argv[1];
    int needs_args = strcmp(command, "init") != 0 && strcmp(command, "write-tree") != 0;
    if (needs_args && argc < 3) die("%s: missing arguments", command);

    if (strcmp(command, "init") == 0) {
        repo_init(&repo, "main");
        printf("Initialized git directory\n");
    } else if (strcmp(command, "cat-file") == 0) {
        if (argc < 4) die("usage: cat-file (-p|-t|-s) <object>");
        cat_file(&repo, argv[2], argv[3]);
    } else if (strcmp(command, "hash-object") == 0) {
        hash_object_command(&repo, argc, argv);
    } else if (strcmp(command, "ls-tree") == 0) {
        ls_tree(&repo, argc, argv);
    } else if (strcmp(command, "write-tree") == 0) {
        char hex[41];
        /* An empty work tree still has a tree: the empty one, as in git. */
        if (!tree_write(&repo, repo.work_tree, hex)) repo_write(&repo, "tree", "", 0, hex);
        printf("%s\n", hex);
    } else if (strcmp(command, "commit-tree") == 0) {
        commit_tree_command(&repo, argc, argv);
    } else if (strcmp(command, "clone") == 0) {
        char *target = argc > 3 ? xstrdup(argv[3]) : clone_default_directory(argv[2]);
        clone_repository(argv[2], target);
        free(target);
    } else {
        fprintf(stderr, "Unknown command: %s\n", command);
        return 1;
    }
    return 0;
}
