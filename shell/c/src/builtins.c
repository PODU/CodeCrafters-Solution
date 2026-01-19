#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "shell.h"

static const char *const BUILTINS[] = {"cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"};

bool is_builtin(const char *name) {
    for (size_t i = 0; i < sizeof BUILTINS / sizeof *BUILTINS; i++) {
        if (strcmp(BUILTINS[i], name) == 0) return true;
    }
    return false;
}

/* Full path of the first executable called name in PATH, malloc'd, or NULL. */
char *find_executable(const char *name) {
    const char *path = getenv("PATH");
    if (!path) return NULL;
    char *dirs = xstrdup(path);
    char *found = NULL;
    for (char *dir = strtok(dirs, ":"); dir && !found; dir = strtok(NULL, ":")) {
        Str candidate;
        str_init(&candidate);
        str_append(&candidate, dir);
        str_push(&candidate, '/');
        str_append(&candidate, name);
        if (is_executable_file(candidate.data)) {
            found = str_take(&candidate);
        }
        str_free(&candidate);
    }
    free(dirs);
    return found;
}

/* Where running name would land: a PATH search, unless it contains a slash. */
char *locate_command(Shell *sh, const char *name) {
    if (!strchr(name, '/')) return find_executable(name);
    char *path = resolve_path(sh, name);
    if (is_executable_file(path)) return path;
    free(path);
    return NULL;
}

static int history_read(History *history, const char *path) {
    FILE *file = fopen(path, "r");
    if (!file) return -1;
    char *line = NULL;
    size_t cap = 0;
    ssize_t len;
    while ((len = getline(&line, &cap, file)) >= 0) {
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = '\0';
        bool blank = true;
        for (ssize_t i = 0; i < len; i++) {
            if (!isspace((unsigned char)line[i])) blank = false;
        }
        if (!blank) strvec_push(&history->entries, xstrdup(line));
    }
    free(line);
    fclose(file);
    return 0;
}

static int history_write(History *history, const char *path, const char *mode, size_t from) {
    FILE *file = fopen(path, mode);
    if (!file) return -1;
    for (size_t i = from; i < history->entries.len; i++) fprintf(file, "%s\n", history->entries.items[i]);
    if (fclose(file) != 0) return -1;
    history->saved = history->entries.len;
    return 0;
}

int history_append_unsaved(History *history, const char *path) {
    return history_write(history, path, "a", history->saved);
}

/* A missing HISTFILE just means starting with no history. */
void history_load_at_startup(History *history, const char *path) {
    history_read(history, path);
    history->saved = history->entries.len;
}

static void history_print(History *history, int out, size_t limit) {
    size_t start = history->entries.len > limit ? history->entries.len - limit : 0;
    for (size_t i = start; i < history->entries.len; i++) fdprintf(out, "%5zu  %s\n", i + 1, history->entries.items[i]);
}

static void builtin_history(Shell *sh, char **args, size_t count, int out, int err) {
    History *history = &sh->history;
    if (count == 0) {
        history_print(history, out, SIZE_MAX);
        return;
    }
    const char *option = args[0];
    if (strcmp(option, "-r") == 0 || strcmp(option, "-w") == 0 || strcmp(option, "-a") == 0) {
        const char *file = count > 1 ? args[1] : getenv("HISTFILE");
        if (!file) {
            fdprintf(err, "history: %s: needs a file name\n", option);
            return;
        }
        char *path = resolve_path(sh, file);
        int result = option[1] == 'r'   ? history_read(history, path)
                     : option[1] == 'w' ? history_write(history, path, "w", 0)
                                        : history_append_unsaved(history, path);
        if (result != 0) fdprintf(err, "history: %s: %s\n", file, strerror(errno));
        free(path);
    } else if (strcmp(option, "-c") == 0) {
        strvec_free(&history->entries);
        history->saved = 0;
    } else {
        char *end;
        errno = 0;
        unsigned long limit = strtoul(option, &end, 10);
        if (*option && isdigit((unsigned char)option[0]) && *end == '\0' && errno == 0) {
            history_print(history, out, (size_t)limit);
        } else {
            fdprintf(err, "history: %s: numeric argument required\n", option);
        }
    }
}

static void builtin_type(Shell *sh, char **names, size_t count, int out, int err) {
    for (size_t i = 0; i < count; i++) {
        if (is_builtin(names[i])) {
            fdprintf(out, "%s is a shell builtin\n", names[i]);
            continue;
        }
        char *location = locate_command(sh, names[i]);
        if (location) {
            fdprintf(out, "%s is %s\n", names[i], location);
            free(location);
        } else {
            fdprintf(err, "%s: not found\n", names[i]);
        }
    }
}

static void builtin_cd(Shell *sh, char **args, size_t count, int err) {
    const char *target = count > 0 ? args[0] : shell_variable(sh, "HOME");
    if (!target) {
        write_str(err, "cd: HOME not set\n");
        return;
    }
    char *directory = resolve_path(sh, target);
    if (is_directory(directory) && chdir(directory) == 0) {
        free(sh->cwd);
        sh->cwd = directory;
        return;
    }
    if (path_exists(directory)) {
        fdprintf(err, "cd: %s: Not a directory\n", target);
    } else {
        fdprintf(err, "cd: %s: No such file or directory\n", target);
    }
    free(directory);
}

static CompletionSpec *find_spec(Shell *sh, const char *name) {
    for (size_t i = 0; i < sh->spec_count; i++) {
        if (strcmp(sh->specs[i].name, name) == 0) return &sh->specs[i];
    }
    return NULL;
}

static void remove_spec(Shell *sh, CompletionSpec *spec) {
    free(spec->name);
    free(spec->script);
    *spec = sh->specs[--sh->spec_count];
}

static int compare_specs(const void *a, const void *b) {
    return strcmp(((const CompletionSpec *)a)->name, ((const CompletionSpec *)b)->name);
}

static void print_spec(Shell *sh, const char *name, int out, int err) {
    CompletionSpec *spec = find_spec(sh, name);
    if (spec) {
        fdprintf(out, "complete -C '%s' %s\n", spec->script, name);
    } else {
        fdprintf(err, "complete: %s: no completion specification\n", name);
    }
}

static void builtin_complete(Shell *sh, char **args, size_t count, int out, int err) {
    const char *option = count > 0 ? args[0] : "-p";
    char **names = count > 0 ? args + 1 : args;
    size_t name_count = count > 0 ? count - 1 : 0;
    if (strcmp(option, "-C") == 0) {
        if (name_count < 2) {
            write_str(err, "complete: usage: complete -C script name [name ...]\n");
            return;
        }
        for (size_t i = 1; i < name_count; i++) {
            CompletionSpec *spec = find_spec(sh, names[i]);
            if (spec) {
                free(spec->script);
                spec->script = xstrdup(names[0]);
                continue;
            }
            sh->specs = xrealloc(sh->specs, (sh->spec_count + 1) * sizeof *sh->specs);
            sh->specs[sh->spec_count++] = (CompletionSpec){xstrdup(names[i]), xstrdup(names[0])};
        }
    } else if (strcmp(option, "-r") == 0) {
        if (name_count == 0) {
            while (sh->spec_count > 0) remove_spec(sh, &sh->specs[0]);
        }
        for (size_t i = 0; i < name_count; i++) {
            CompletionSpec *spec = find_spec(sh, names[i]);
            if (spec) remove_spec(sh, spec);
        }
    } else if (strcmp(option, "-p") == 0) {
        if (name_count == 0) {
            qsort(sh->specs, sh->spec_count, sizeof *sh->specs, compare_specs);
            for (size_t i = 0; i < sh->spec_count; i++) print_spec(sh, sh->specs[i].name, out, err);
        }
        for (size_t i = 0; i < name_count; i++) print_spec(sh, names[i], out, err);
    } else {
        fdprintf(err, "complete: %s: invalid option\n", option);
    }
}

static Variable *find_variable(Shell *sh, const char *name) {
    for (size_t i = 0; i < sh->variable_count; i++) {
        if (strcmp(sh->variables[i].name, name) == 0) return &sh->variables[i];
    }
    return NULL;
}

static void describe_variable(Shell *sh, const char *name, int out, int err) {
    Variable *variable = find_variable(sh, name);
    const char *env = getenv(name);
    if (variable && !variable->value) {
        fdprintf(out, "declare -- %s\n", name);
    } else if (variable || env) {
        Str escaped;
        str_init(&escaped);
        for (const char *c = variable ? variable->value : env; *c; c++) {
            if (strchr("\\\"$`", *c)) str_push(&escaped, '\\');
            str_push(&escaped, *c);
        }
        fdprintf(out, "declare %s %s=\"%s\"\n", variable ? "--" : "-x", name, escaped.data);
        str_free(&escaped);
    } else {
        fdprintf(err, "declare: %s: not found\n", name);
    }
}

static int compare_variables(const void *a, const void *b) {
    return strcmp(((const Variable *)a)->name, ((const Variable *)b)->name);
}

static void builtin_declare(Shell *sh, char **args, size_t count, int out, int err) {
    if (count == 0 || (count == 1 && strcmp(args[0], "-p") == 0)) {
        qsort(sh->variables, sh->variable_count, sizeof *sh->variables, compare_variables);
        for (size_t i = 0; i < sh->variable_count; i++) describe_variable(sh, sh->variables[i].name, out, err);
        return;
    }
    if (strcmp(args[0], "-p") == 0) {
        for (size_t i = 1; i < count; i++) describe_variable(sh, args[i], out, err);
        return;
    }
    for (size_t i = 0; i < count; i++) {
        const char *equals = strchr(args[i], '=');
        char *name = equals ? xstrndup(args[i], (size_t)(equals - args[i])) : xstrdup(args[i]);
        Variable *variable = find_variable(sh, name);
        if (!is_valid_name(name)) {
            fdprintf(err, "declare: `%s': not a valid identifier\n", args[i]);
            free(name);
        } else if (variable) {
            if (equals) {
                free(variable->value);
                variable->value = xstrdup(equals + 1);
            }
            free(name);
        } else {
            sh->variables = xrealloc(sh->variables, (sh->variable_count + 1) * sizeof *sh->variables);
            /* With no "=", the name is declared but has no value yet. */
            sh->variables[sh->variable_count++] = (Variable){name, equals ? xstrdup(equals + 1) : NULL};
        }
    }
}

void run_builtin(Shell *sh, const StrVec *argv, int out, int err) {
    const char *name = argv->items[0];
    char **args = argv->items + 1;
    size_t count = argv->len - 1;
    if (strcmp(name, "echo") == 0) {
        Str line;
        str_init(&line);
        for (size_t i = 0; i < count; i++) {
            if (i > 0) str_push(&line, ' ');
            str_append(&line, args[i]);
        }
        str_push(&line, '\n');
        write_all(out, line.data, line.len);
        str_free(&line);
    } else if (strcmp(name, "exit") == 0) {
        exit_requested = true;
        exit_status = 0;
        if (count > 0) {
            char *end;
            long status = strtol(args[0], &end, 10);
            exit_status = (*args[0] && *end == '\0') ? (int)status : 2;
        }
    } else if (strcmp(name, "pwd") == 0) {
        fdprintf(out, "%s\n", sh->cwd);
    } else if (strcmp(name, "cd") == 0) {
        builtin_cd(sh, args, count, err);
    } else if (strcmp(name, "type") == 0) {
        builtin_type(sh, args, count, out, err);
    } else if (strcmp(name, "history") == 0) {
        builtin_history(sh, args, count, out, err);
    } else if (strcmp(name, "jobs") == 0) {
        report_jobs(sh, out, true);
    } else if (strcmp(name, "complete") == 0) {
        builtin_complete(sh, args, count, out, err);
    } else if (strcmp(name, "declare") == 0) {
        builtin_declare(sh, args, count, out, err);
    }
}
