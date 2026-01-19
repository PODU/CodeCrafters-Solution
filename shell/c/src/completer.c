/* Decides what pressing TAB should do. Showing the result is the line editor's job. */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "shell.h"

static const char CHARS_TO_ESCAPE[] = " \t'\"\\$&|<>;()*?#`!";

/* Which word the cursor is on, read with the same quote and escape rules as the parser. */
typedef struct {
    StrVec earlier;
    Str text;
    size_t start;
    bool after_redirection;
} WordUnderCursor;

static void finish_word(WordUnderCursor *w, Str *current, size_t next_start) {
    if (current->len > 0) {
        if (!w->after_redirection) strvec_push(&w->earlier, xstrdup(current->data));
        w->after_redirection = false;
        str_clear(current);
    }
    w->start = next_start;
}

static void scan_word(WordUnderCursor *w, const char *line, size_t cursor) {
    memset(w, 0, sizeof *w);
    str_init(&w->text);
    char quote = 0;
    for (size_t i = 0; i < cursor; i++) {
        char c = line[i];
        bool has_next = i + 1 < cursor;
        if (quote == '\'') {
            if (c == '\'') quote = 0;
            else str_push(&w->text, c);
        } else if (quote == '"') {
            if (c == '"') quote = 0;
            else if (c == '\\' && has_next && strchr("\"\\$`", line[i + 1])) str_push(&w->text, line[++i]);
            else str_push(&w->text, c);
        } else if (c == '\'' || c == '"') {
            quote = c;
        } else if (c == '\\' && has_next) {
            str_push(&w->text, line[++i]);
        } else if (isspace((unsigned char)c)) {
            finish_word(w, &w->text, i + 1);
        } else if (c == '|' || c == '&') {
            finish_word(w, &w->text, i + 1);
            strvec_free(&w->earlier); /* a new command starts here */
            w->after_redirection = false;
        } else if (c == '>') {
            finish_word(w, &w->text, i + 1);
            w->after_redirection = true;
        } else {
            str_push(&w->text, c);
        }
    }
}

/* name -> is a directory, kept sorted and unique once finalised. */
typedef struct {
    char *name;
    bool is_directory;
} Candidate;

typedef struct {
    Candidate *items;
    size_t len;
} Candidates;

static void add_candidate(Candidates *c, const char *name, bool is_directory) {
    c->items = xrealloc(c->items, (c->len + 1) * sizeof *c->items);
    c->items[c->len++] = (Candidate){xstrdup(name), is_directory};
}

static int compare_candidates(const void *a, const void *b) {
    return strcmp(((const Candidate *)a)->name, ((const Candidate *)b)->name);
}

static void sort_unique(Candidates *c) {
    qsort(c->items, c->len, sizeof *c->items, compare_candidates);
    size_t kept = 0;
    for (size_t i = 0; i < c->len; i++) {
        if (kept > 0 && strcmp(c->items[kept - 1].name, c->items[i].name) == 0) {
            free(c->items[i].name);
        } else {
            c->items[kept++] = c->items[i];
        }
    }
    c->len = kept;
}

static void free_candidates(Candidates *c) {
    for (size_t i = 0; i < c->len; i++) free(c->items[i].name);
    free(c->items);
}

static char *render(const char *text, bool escape) {
    Str out;
    str_init(&out);
    for (const char *p = text; *p; p++) {
        if (escape && strchr(CHARS_TO_ESCAPE, *p)) str_push(&out, '\\');
        str_push(&out, *p);
    }
    return out.data; // the caller owns it now
}

/*
 * One match is completed in full, several are completed as far as they agree, and
 * otherwise the user has a choice to make.
 */
static Completion choose(WordUnderCursor *w, const char *directory_part, Candidates *c, bool escape) {
    Completion completion = {.word_start = w->start};
    sort_unique(c);
    if (c->len == 0) return completion;

    Str text;
    str_init(&text);
    str_append(&text, directory_part);
    if (c->len == 1) {
        str_append(&text, c->items[0].name);
        char *rendered = render(text.data, escape);
        str_clear(&text);
        str_append(&text, rendered);
        str_push(&text, c->items[0].is_directory ? '/' : ' ');
        free(rendered);
        completion.replacement = str_take(&text);
        str_free(&text);
        return completion;
    }

    /* In sorted order the first and last names differ the most, so what they share,
       everything in between shares too. */
    const char *first = c->items[0].name, *last = c->items[c->len - 1].name;
    size_t common = 0;
    while (first[common] && first[common] == last[common]) common++;
    const char *typed = w->text.data + strlen(directory_part);
    if (common > strlen(typed) && strncmp(first, typed, strlen(typed)) == 0) {
        str_append_n(&text, first, common);
        completion.replacement = render(text.data, escape);
    } else {
        for (size_t i = 0; i < c->len; i++) {
            Str choice;
            str_init(&choice);
            str_append(&choice, c->items[i].name);
            if (c->items[i].is_directory) str_push(&choice, '/');
            strvec_push(&completion.choices, str_take(&choice));
            str_free(&choice);
        }
    }
    str_free(&text);
    return completion;
}

static void add_executables(Candidates *c, const char *prefix) {
    const char *path = getenv("PATH");
    if (!path) return;
    char *dirs = xstrdup(path);
    for (char *dir = strtok(dirs, ":"); dir; dir = strtok(NULL, ":")) {
        DIR *d = opendir(dir);
        if (!d) continue; /* PATH often lists directories that don't exist */
        struct dirent *entry;
        while ((entry = readdir(d))) {
            if (strncmp(entry->d_name, prefix, strlen(prefix)) != 0) continue;
            char *full = NULL;
            if (asprintf(&full, "%s/%s", dir, entry->d_name) < 0) continue;
            if (is_executable_file(full)) add_candidate(c, entry->d_name, false);
            free(full);
        }
        closedir(d);
    }
    free(dirs);
}

static void add_files(Shell *sh, Candidates *c, const char *directory_part, const char *prefix) {
    const char *home = shell_variable(sh, "HOME");
    char *directory = NULL;
    if (strncmp(directory_part, "~/", 2) == 0 && home) {
        if (asprintf(&directory, "%s/%s", home, directory_part + 2) < 0) return;
    } else {
        directory = resolve_path(sh, *directory_part ? directory_part : ".");
    }
    DIR *d = opendir(directory);
    if (d) {
        struct dirent *entry;
        while ((entry = readdir(d))) {
            if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
            if (strncmp(entry->d_name, prefix, strlen(prefix)) != 0) continue;
            char *full = NULL;
            if (asprintf(&full, "%s/%s", directory, entry->d_name) < 0) continue;
            add_candidate(c, entry->d_name, is_directory(full));
            free(full);
        }
        closedir(d);
    }
    free(directory);
}

/* bash's calling convention: the command, the word being completed and the word before
   it. For `git <TAB>` the word before it is `git` itself. */
static void add_script_output(Candidates *c, const char *script, WordUnderCursor *w, const char *line, size_t cursor) {
    int fds[2];
    if (pipe(fds) != 0) return;
    const char *command = w->earlier.len ? w->earlier.items[0] : "";
    const char *previous = w->earlier.len ? w->earlier.items[w->earlier.len - 1] : "";
    pid_t pid = fork();
    if (pid == 0) {
        char point[32];
        snprintf(point, sizeof point, "%zu", cursor); /* the cursor is already a byte offset */
        setenv("COMP_LINE", line, 1);
        setenv("COMP_POINT", point, 1);
        int null = open("/dev/null", O_RDWR);
        if (null >= 0) {
            dup2(null, STDIN_FILENO);
            dup2(null, STDERR_FILENO);
            close(null);
        }
        dup2(fds[1], STDOUT_FILENO);
        close(fds[0]);
        close(fds[1]);
        execl(script, script, command, w->text.data, previous, (char *)NULL);
        _exit(127);
    }
    close(fds[1]);
    if (pid < 0) {
        close(fds[0]);
        return;
    }
    Str output;
    str_init(&output);
    char buffer[4096];
    ssize_t n;
    while ((n = read(fds[0], buffer, sizeof buffer)) != 0) {
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        str_append_n(&output, buffer, (size_t)n);
    }
    close(fds[0]);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {
    }
    for (char *saved = NULL, *candidate = strtok_r(output.data, "\r\n", &saved); candidate;
         candidate = strtok_r(NULL, "\r\n", &saved)) {
        bool blank = true;
        for (char *p = candidate; *p; p++) {
            if (!isspace((unsigned char)*p)) blank = false;
        }
        if (!blank) add_candidate(c, candidate, false);
    }
    str_free(&output);
}

static const char *find_script(Shell *sh, const char *command) {
    for (size_t i = 0; i < sh->spec_count; i++) {
        if (strcmp(sh->specs[i].name, command) == 0) return sh->specs[i].script;
    }
    return NULL;
}

Completion complete_line(Shell *sh, const char *line, size_t cursor) {
    WordUnderCursor w;
    scan_word(&w, line, cursor);
    Candidates candidates = {0};
    Completion completion;
    bool command_position = w.earlier.len == 0 && !w.after_redirection;
    const char *script = !command_position && !w.after_redirection ? find_script(sh, w.earlier.items[0]) : NULL;

    if (command_position && !strchr(w.text.data, '/')) {
        add_executables(&candidates, w.text.data);
        static const char *const builtins[] = {"cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"};
        for (size_t i = 0; i < sizeof builtins / sizeof *builtins; i++) {
            if (strncmp(builtins[i], w.text.data, w.text.len) == 0) add_candidate(&candidates, builtins[i], false);
        }
        completion = choose(&w, "", &candidates, true);
    } else if (script) {
        add_script_output(&candidates, script, &w, line, cursor);
        /* Scripts answer with exact text, so it goes in as is. */
        completion = choose(&w, "", &candidates, false);
    } else {
        char *slash = strrchr(w.text.data, '/');
        size_t split = slash ? (size_t)(slash - w.text.data) + 1 : 0;
        char *directory_part = xstrndup(w.text.data, split);
        add_files(sh, &candidates, directory_part, w.text.data + split);
        completion = choose(&w, directory_part, &candidates, true);
        free(directory_part);
    }

    free_candidates(&candidates);
    strvec_free(&w.earlier);
    str_free(&w.text);
    return completion;
}

void free_completion(Completion *completion) {
    free(completion->replacement);
    strvec_free(&completion->choices);
}
