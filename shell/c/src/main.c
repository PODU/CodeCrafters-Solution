#define _GNU_SOURCE
#include <ctype.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "shell.h"

bool exit_requested = false;
int exit_status = 0;

/* Shell variables win, then the environment. NULL if it's set in neither. */
const char *shell_variable(Shell *sh, const char *name) {
    for (size_t i = 0; i < sh->variable_count; i++) {
        if (strcmp(sh->variables[i].name, name) == 0 && sh->variables[i].value) return sh->variables[i].value;
    }
    return getenv(name);
}

/* An absolute, lexically normalised path (malloc'd). Symlinks are left alone, so pwd
   shows the path the user went through. */
char *resolve_path(Shell *sh, const char *path) {
    Str joined;
    str_init(&joined);
    if (path[0] != '/') {
        str_append(&joined, sh->cwd);
        str_push(&joined, '/');
    }
    str_append(&joined, path);

    Str result;
    str_init(&result);
    char *saved = NULL;
    for (char *part = strtok_r(joined.data, "/", &saved); part; part = strtok_r(NULL, "/", &saved)) {
        if (strcmp(part, ".") == 0) continue;
        if (strcmp(part, "..") == 0) {
            char *slash = strrchr(result.data, '/');
            result.len = slash ? (size_t)(slash - result.data) : 0;
            result.data[result.len] = '\0';
            continue;
        }
        str_push(&result, '/');
        str_append(&result, part);
    }
    if (result.len == 0) str_push(&result, '/');
    str_free(&joined);
    return result.data;
}

static void ignore_interrupt(int signal_number) { (void)signal_number; }

static bool is_blank(const char *line) {
    for (const char *p = line; *p; p++) {
        if (!isspace((unsigned char)*p)) return false;
    }
    return true;
}

static void execute(Shell *sh, const char *line) {
    ParsedLine parsed;
    const char *token = NULL;
    if (!parse_line(sh, line, &parsed, &token)) {
        fdprintf(STDERR_FILENO, "syntax error near unexpected token `%s'\n", token);
        return;
    }
    if (parsed.count == 0) {
        free_parsed_line(&parsed);
        return;
    }
    Pipeline pipeline = start_pipeline(sh, &parsed);
    if (parsed.background) {
        /* The job's text is the line without its trailing &. */
        const char *start = line;
        while (isspace((unsigned char)*start)) start++;
        size_t len = strlen(start);
        while (len > 0 && isspace((unsigned char)start[len - 1])) len--;
        if (len > 0 && start[len - 1] == '&') len--;
        while (len > 0 && isspace((unsigned char)start[len - 1])) len--;
        pid_t pid = pipeline.last ? pipeline.last : getpid();
        int number = add_job(sh, pipeline, xstrndup(start, len));
        fdprintf(STDOUT_FILENO, "[%d] %d\n", number, (int)pid);
    } else {
        wait_pipeline(&pipeline);
        free_pipeline(&pipeline);
    }
    free_parsed_line(&parsed);
}

int main(void) {
    /* Ctrl-C goes to the whole foreground process group. It should stop the running
       command and leave the shell alone. A handler, unlike SIG_IGN, resets on exec. */
    struct sigaction action = {0};
    action.sa_handler = ignore_interrupt;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);

    Shell sh = {0};
    char *cwd = getcwd(NULL, 0);
    sh.cwd = xstrdup(cwd ? cwd : "/");
    free(cwd);
    editor_init();

    const char *history_file = getenv("HISTFILE");
    if (history_file) {
        char *path = resolve_path(&sh, history_file);
        history_load_at_startup(&sh.history, path);
        free(path);
    }

    while (!exit_requested) {
        report_jobs(&sh, STDOUT_FILENO, false);
        char *line = read_line(&sh, "$ ");
        if (!line) break;
        if (!is_blank(line)) {
            strvec_push(&sh.history.entries, xstrdup(line));
            execute(&sh, line);
        }
        free(line);
    }

    if (history_file) {
        char *path = resolve_path(&sh, history_file);
        history_append_unsaved(&sh.history, path);
        free(path);
    }
    return exit_status;
}
