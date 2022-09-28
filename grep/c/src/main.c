#define _POSIX_C_SOURCE 200809L /* for isatty, opendir and stat in strict C modes */

#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "regex.h"

#define HIGHLIGHT_START "\033[01;31m"
#define HIGHLIGHT_END "\033[m"
#define USAGE "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]"

typedef struct {
    const Regex *regex;
    int only_matching;
    int recursive;
    int highlight;
    int any_line_matched;
    int any_errors;
} Grep;

static void *checked_malloc(size_t size) {
    void *memory = malloc(size == 0 ? 1 : size);
    if (memory == NULL) {
        fputs("grep: memory exhausted\n", stderr);
        exit(2);
    }
    return memory;
}

static void error(Grep *grep, const char *name, const char *message) {
    fflush(stdout);
    fprintf(stderr, "grep: %s: %s\n", name, message);
    grep->any_errors = 1;
}

static void paint(const Grep *grep, const unsigned char *bytes, size_t length) {
    if (grep->highlight) {
        fputs(HIGHLIGHT_START, stdout);
    }
    fwrite(bytes, 1, length, stdout);
    if (grep->highlight) {
        fputs(HIGHLIGHT_END, stdout);
    }
}

static void search_line(Grep *grep, const unsigned char *line, size_t length, const char *file_name) {
    uint32_t *text = checked_malloc(length * sizeof(uint32_t));
    size_t *offsets = checked_malloc((length + 1) * sizeof(size_t));
    size_t count = utf8_decode(line, length, text, offsets);
    size_t start, end, from = 0, written = 0;

    if (!regex_find(grep->regex, text, count, 0, &start, &end)) {
        free(text);
        free(offsets);
        return;
    }
    grep->any_line_matched = 1;

    if (!grep->only_matching && !grep->highlight) {
        if (file_name != NULL) {
            printf("%s:", file_name);
        }
        fwrite(line, 1, length, stdout);
        putchar('\n');
        free(text);
        free(offsets);
        return;
    }

    if (!grep->only_matching && file_name != NULL) {
        printf("%s:", file_name);
    }
    /* Every non-overlapping match, left to right. Empty matches are skipped, since there's nothing to print or colour. */
    while (from <= count && regex_find(grep->regex, text, count, from, &start, &end)) {
        if (end == start) {
            from = start + 1;
            continue;
        }
        if (grep->only_matching) {
            if (file_name != NULL) {
                printf("%s:", file_name);
            }
            paint(grep, line + offsets[start], offsets[end] - offsets[start]);
            putchar('\n');
        } else {
            fwrite(line + written, 1, offsets[start] - written, stdout);
            paint(grep, line + offsets[start], offsets[end] - offsets[start]);
            written = offsets[end];
        }
        from = end;
    }
    if (!grep->only_matching) {
        fwrite(line + written, 1, length - written, stdout);
        putchar('\n');
    }
    free(text);
    free(offsets);
}

/* Lines split on \n. A newline at the very end finishes the last line rather than starting a new one. */
static void search(Grep *grep, const unsigned char *content, size_t length, const char *file_name) {
    size_t start = 0;
    const unsigned char *newline;
    while (start < length && (newline = memchr(content + start, '\n', length - start)) != NULL) {
        size_t end = (size_t)(newline - content);
        search_line(grep, content + start, end - start, file_name);
        start = end + 1;
    }
    /* Completely empty input still counts as one empty line, so a pattern like \d? can match it. */
    if (start < length || length == 0) {
        search_line(grep, content + start, length - start, file_name);
    }
}

/* Reads a whole stream. Returns NULL (with errno set) on a read error. */
static unsigned char *read_all(FILE *stream, size_t *length) {
    size_t capacity = 65536, used = 0;
    unsigned char *buffer = checked_malloc(capacity);
    for (;;) {
        size_t got = fread(buffer + used, 1, capacity - used, stream);
        used += got;
        if (used < capacity) {
            if (ferror(stream)) {
                free(buffer);
                return NULL;
            }
            break;
        }
        capacity *= 2;
        buffer = realloc(buffer, capacity);
        if (buffer == NULL) {
            fputs("grep: memory exhausted\n", stderr);
            exit(2);
        }
    }
    *length = used;
    return buffer;
}

static void search_file(Grep *grep, const char *path, const char *name, int show_name) {
    FILE *file = fopen(path, "rb");
    unsigned char *content;
    size_t length = 0;
    if (file == NULL) {
        error(grep, name, strerror(errno));
        return;
    }
    content = read_all(file, &length);
    if (content == NULL) {
        error(grep, name, strerror(errno));
    } else {
        search(grep, content, length, show_name ? name : NULL);
        free(content);
    }
    fclose(file);
}

static int compare_names(const void *a, const void *b) {
    return strcmp(*(const char *const *)a, *(const char *const *)b);
}

static char *join(const char *a, const char *b, const char *c) {
    size_t la = strlen(a), lb = strlen(b), lc = strlen(c);
    char *joined = checked_malloc(la + lb + lc + 1);
    memcpy(joined, a, la);
    memcpy(joined + la, b, lb);
    memcpy(joined + la + lb, c, lc + 1);
    return joined;
}

/*
 * Depth first, in name order. path is where the directory is on disk, prefix is
 * what goes in front of its entries' names in the output ("" or "dir/").
 */
static void walk(Grep *grep, const char *path, const char *prefix) {
    DIR *directory = opendir(path);
    struct dirent *entry;
    char **names = NULL;
    size_t count = 0, capacity = 0, i;
    const char *separator = path[strlen(path) - 1] == '/' ? "" : "/";

    if (directory == NULL) {
        error(grep, path, strerror(errno));
        return;
    }
    while ((entry = readdir(directory)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
            continue;
        }
        if (count == capacity) {
            capacity = capacity ? capacity * 2 : 16;
            names = realloc(names, capacity * sizeof(char *));
            if (names == NULL) {
                fputs("grep: memory exhausted\n", stderr);
                exit(2);
            }
        }
        names[count++] = join(entry->d_name, "", "");
    }
    closedir(directory);
    if (count > 0) {
        qsort(names, count, sizeof(char *), compare_names);
    }

    for (i = 0; i < count; i++) {
        char *child_path = join(path, separator, names[i]);
        char *child_name = join(prefix, names[i], "");
        struct stat info;
        if (stat(child_path, &info) == 0) {
            if (S_ISDIR(info.st_mode)) {
                char *child_prefix = join(child_name, "/", "");
                walk(grep, child_path, child_prefix);
                free(child_prefix);
            } else if (S_ISREG(info.st_mode)) {
                search_file(grep, child_path, child_name, 1);
            }
        }
        free(child_path);
        free(child_name);
        free(names[i]);
    }
    free(names);
}

/* "dir/" and "dir" both mean dir, and its files show up as dir/name. */
static char *without_trailing_slashes(const char *path) {
    char *trimmed = join(path, "", "");
    size_t length = strlen(trimmed);
    while (length > 1 && trimmed[length - 1] == '/') {
        trimmed[--length] = '\0';
    }
    return trimmed;
}

/* Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong. */
static int run(Grep *grep, char **files, int file_count) {
    if (file_count == 0 && grep->recursive) {
        walk(grep, ".", ""); /* paths like grep shows them: fruits.txt, not ./fruits.txt */
    } else if (file_count == 0) {
        size_t length = 0;
        unsigned char *content = read_all(stdin, &length);
        if (content == NULL) {
            error(grep, "(standard input)", strerror(errno));
        } else {
            search(grep, content, length, NULL);
            free(content);
        }
    } else {
        int show_names = file_count > 1, i;
        for (i = 0; i < file_count; i++) {
            char *trimmed = without_trailing_slashes(files[i]);
            struct stat info;
            if (stat(trimmed, &info) == 0 && S_ISDIR(info.st_mode)) {
                if (grep->recursive) {
                    char *prefix = join(trimmed, trimmed[strlen(trimmed) - 1] == '/' ? "" : "/", "");
                    walk(grep, trimmed, prefix);
                    free(prefix);
                } else {
                    error(grep, files[i], "Is a directory");
                }
            } else {
                search_file(grep, files[i], files[i], show_names);
            }
            free(trimmed);
        }
    }
    fflush(stdout);
    if (grep->any_errors) {
        return 2;
    }
    return grep->any_line_matched ? 0 : 1;
}

static void usage_error(const char *message) {
    if (message != NULL) {
        fprintf(stderr, "grep: %s\n", message);
    }
    fprintf(stderr, "%s\n", USAGE);
    exit(2);
}

int main(int argc, char **argv) {
    Grep grep;
    const char *pattern = NULL;
    const char *color = "never";
    char **files = checked_malloc((size_t)argc * sizeof(char *));
    int file_count = 0, options_over = 0, i, exit_code;
    uint32_t *pattern_points;
    size_t pattern_length;
    const char *compile_error = NULL;
    Regex *regex;

    memset(&grep, 0, sizeof grep);
    for (i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (options_over || arg[0] != '-' || strcmp(arg, "-") == 0) {
            if (pattern == NULL) {
                pattern = arg;
            } else {
                files[file_count++] = argv[i];
            }
        } else if (strcmp(arg, "--") == 0) {
            options_over = 1;
        } else if (strncmp(arg, "--color", 7) == 0) {
            color = strncmp(arg, "--color=", 8) == 0 ? arg + 8 : "auto";
            if (strcmp(color, "always") != 0 && strcmp(color, "never") != 0 && strcmp(color, "auto") != 0) {
                char message[256];
                snprintf(message, sizeof message, "invalid argument '%s' for '--color'", color);
                usage_error(message);
            }
        } else if (strcmp(arg, "-e") == 0 && i + 1 < argc) {
            pattern = argv[++i];
        } else {
            /* Short flags can be bunched together, as in -oE. */
            const char *flag;
            for (flag = arg + 1; *flag != '\0'; flag++) {
                if (*flag == 'E') {
                    /* extended syntax is the only kind we speak */
                } else if (*flag == 'o') {
                    grep.only_matching = 1;
                } else if (*flag == 'r') {
                    grep.recursive = 1;
                } else {
                    char message[64];
                    snprintf(message, sizeof message, "invalid option -- '%c'", *flag);
                    usage_error(message);
                }
            }
        }
    }
    if (pattern == NULL) {
        usage_error(NULL);
    }

    pattern_points = checked_malloc(strlen(pattern) * sizeof(uint32_t));
    pattern_length = utf8_decode((const unsigned char *)pattern, strlen(pattern), pattern_points, NULL);
    regex = regex_compile(pattern_points, pattern_length, &compile_error);
    if (regex == NULL) {
        fprintf(stderr, "grep: %s\n", compile_error);
        return 2;
    }

    grep.regex = regex;
    grep.highlight = strcmp(color, "always") == 0 || (strcmp(color, "auto") == 0 && isatty(STDOUT_FILENO));
    exit_code = run(&grep, files, file_count);

    regex_free(regex);
    free(pattern_points);
    free(files);
    return exit_code;
}
