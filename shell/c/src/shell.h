#ifndef SHELL_SHELL_H
#define SHELL_SHELL_H

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

#include "util.h"

typedef struct {
    int fd; /* 1 for stdout, 2 for stderr */
    char *target;
    bool append;
} Redirection;

typedef struct {
    StrVec argv;
    Redirection *redirections;
    size_t redirection_count;
} Command;

/* A whole input line: one command, or several joined by pipes, maybe ending in &. */
typedef struct {
    Command *commands;
    size_t count;
    bool background;
} ParsedLine;

typedef struct {
    char *name;
    char *value; /* NULL: declared without a value */
} Variable;

typedef struct {
    char *name;
    char *script;
} CompletionSpec;

typedef struct {
    StrVec entries;
    size_t saved; /* entries before this index are already on disk, so -a skips them */
} History;

/* Everything started for one line. Its fate is decided by the last command. */
typedef struct {
    pid_t *pids;
    bool *reaped;
    size_t count;
    pid_t last; /* 0 when the line ran inside the shell */
} Pipeline;

typedef struct {
    int number;
    Pipeline pipeline;
    char *command;
} Job;

typedef struct {
    char *cwd; /* logical: the path the user went through, symlinks untouched */
    Variable *variables;
    size_t variable_count;
    CompletionSpec *specs;
    size_t spec_count;
    History history;
    Job *jobs;
    size_t job_count;
} Shell;

/* Set by the exit builtin when it runs inside the shell. */
extern bool exit_requested;
extern int exit_status;

/* parser.c */
bool is_valid_name(const char *name);
/* On a syntax error, returns false and sets *error_token. */
bool parse_line(Shell *sh, const char *line, ParsedLine *out, const char **error_token);
void free_parsed_line(ParsedLine *parsed);

/* main.c */
const char *shell_variable(Shell *sh, const char *name);
char *resolve_path(Shell *sh, const char *path);

/* builtins.c */
bool is_builtin(const char *name);
char *find_executable(const char *name);
char *locate_command(Shell *sh, const char *name);
void run_builtin(Shell *sh, const StrVec *argv, int out, int err);
void history_load_at_startup(History *history, const char *path);
int history_append_unsaved(History *history, const char *path);

/* runner.c */
Pipeline start_pipeline(Shell *sh, ParsedLine *parsed);
void wait_pipeline(Pipeline *pipeline);
bool pipeline_finished(Pipeline *pipeline);
void stop_stragglers(Pipeline *pipeline);
void free_pipeline(Pipeline *pipeline);
int add_job(Shell *sh, Pipeline pipeline, char *command);
void report_jobs(Shell *sh, int out, bool include_running);

/* completer.c */

/*
 * What TAB should do. If replacement is set it replaces line[word_start, cursor) (byte
 * offsets); otherwise choices lists what the user could pick from (empty if nothing matched).
 */
typedef struct {
    size_t word_start;
    char *replacement;
    StrVec choices;
} Completion;

Completion complete_line(Shell *sh, const char *line, size_t cursor);
void free_completion(Completion *completion);

/* editor.c */
void editor_init(void);
void editor_restore_terminal(void);
/* Returns a malloc'd line, or NULL at end of input. */
char *read_line(Shell *sh, const char *prompt);

#endif
