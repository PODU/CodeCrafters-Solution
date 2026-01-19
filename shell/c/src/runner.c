/* Starts programs and builtins, connects them with pipes and keeps track of jobs. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "shell.h"

/* How long the rest of a pipeline gets once its last command is done. */
#define STRAGGLER_GRACE_NS 200000000L

/* Where a command's output goes. NULL means "wherever the pipeline sends it". */
typedef struct {
    char *stdout_path;
    char *stderr_path;
    bool ok; /* false if a target couldn't be opened, which skips the command */
} Targets;

/*
 * Creates or truncates every target up front, like a shell does before running
 * anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite itself.
 */
static Targets open_redirections(Shell *sh, const Command *command) {
    Targets targets = {.ok = true};
    for (size_t i = 0; i < command->redirection_count; i++) {
        const Redirection *r = &command->redirections[i];
        char *path = resolve_path(sh, r->target);
        int fd = is_directory(path) ? -1 : open(path, O_WRONLY | O_CREAT | (r->append ? O_APPEND : O_TRUNC), 0644);
        if (fd < 0) {
            const char *reason = is_directory(path)      ? "Is a directory"
                                 : errno == ENOENT || errno == ENOTDIR ? "No such file or directory"
                                 : errno == EACCES       ? "Permission denied"
                                                         : strerror(errno);
            fdprintf(STDERR_FILENO, "%s: %s\n", r->target, reason);
            free(path);
            targets.ok = false;
            return targets;
        }
        close(fd);
        char **slot = r->fd == 2 ? &targets.stderr_path : &targets.stdout_path;
        free(*slot);
        *slot = path;
    }
    return targets;
}

static void free_targets(Targets *targets) {
    free(targets->stdout_path);
    free(targets->stderr_path);
}

static int open_for_append(const char *path) { return open(path, O_WRONLY | O_APPEND); }

static pid_t wait_for(pid_t pid, int options) {
    pid_t result;
    do {
        result = waitpid(pid, NULL, options);
    } while (result < 0 && errno == EINTR);
    return result;
}

/* Runs inside the forked child: wires up its descriptors and becomes the command. */
static void become_command(Shell *sh, const Command *command, const Targets *targets, const char *program) {
    signal(SIGINT, SIG_DFL);
    if (!targets->ok) _exit(1);
    const char *paths[] = {targets->stdout_path, targets->stderr_path};
    for (int i = 0; i < 2; i++) {
        if (!paths[i]) continue;
        int fd = open_for_append(paths[i]);
        if (fd < 0) _exit(1);
        dup2(fd, i + 1);
        close(fd);
    }
    if (command->argv.len == 0) _exit(0);

    const char *name = command->argv.items[0];
    if (program) {
        /* argv[0] stays as typed, so the program sees its own short name. */
        char **argv = strvec_argv(&command->argv);
        execv(program, argv);
        fdprintf(STDERR_FILENO, "%s: %s\n", name, strerror(errno));
        _exit(126);
    }
    if (!is_builtin(name)) {
        fdprintf(STDERR_FILENO, "%s: command not found\n", name);
        _exit(127);
    }
    /* In a pipeline each part is really a subshell, so cd and exit can't affect us. */
    if (strcmp(name, "cd") != 0 && strcmp(name, "exit") != 0) run_builtin(sh, &command->argv, STDOUT_FILENO, STDERR_FILENO);
    _exit(0);
}

/* A lone foreground builtin (or unknown command) runs right here, so cd and exit work. */
static void run_inline(Shell *sh, const Command *command, const Targets *targets) {
    if (!targets->ok || command->argv.len == 0) return;
    int out = targets->stdout_path ? open_for_append(targets->stdout_path) : STDOUT_FILENO;
    int err = targets->stderr_path ? open_for_append(targets->stderr_path) : STDERR_FILENO;
    if (out >= 0 && err >= 0) {
        const char *name = command->argv.items[0];
        if (is_builtin(name)) {
            run_builtin(sh, &command->argv, out, err);
        } else {
            fdprintf(err, "%s: command not found\n", name);
        }
    }
    if (out > STDERR_FILENO) close(out);
    if (err > STDERR_FILENO) close(err);
}

static char *program_for(Shell *sh, const Command *command, const Targets *targets) {
    if (!targets->ok || command->argv.len == 0 || is_builtin(command->argv.items[0])) return NULL;
    return locate_command(sh, command->argv.items[0]);
}

Pipeline start_pipeline(Shell *sh, ParsedLine *parsed) {
    size_t count = parsed->count;
    Pipeline pipeline = {0};
    Targets *targets = xmalloc(count * sizeof *targets);
    for (size_t i = 0; i < count; i++) targets[i] = open_redirections(sh, &parsed->commands[i]);

    char *lone_program = count == 1 && !parsed->background ? program_for(sh, &parsed->commands[0], &targets[0]) : NULL;
    if (count == 1 && !parsed->background && !lone_program) {
        run_inline(sh, &parsed->commands[0], &targets[0]);
        free_targets(&targets[0]);
        free(targets);
        return pipeline;
    }
    free(lone_program);

    pipeline.pids = xmalloc(count * sizeof *pipeline.pids);
    pipeline.reaped = xmalloc(count * sizeof *pipeline.reaped);
    int previous = -1; /* the reading end of the pipe from the command before */
    for (size_t i = 0; i < count; i++) {
        const Command *command = &parsed->commands[i];
        int fds[2] = {-1, -1};
        if (i + 1 < count && pipe(fds) != 0) fdprintf(STDERR_FILENO, "shell: pipe: %s\n", strerror(errno));
        char *program = program_for(sh, command, &targets[i]);

        pid_t pid = fork();
        if (pid == 0) {
            if (previous >= 0) {
                dup2(previous, STDIN_FILENO);
                close(previous);
            } else if (i == 0 && parsed->background) {
                int null = open("/dev/null", O_RDONLY);
                if (null >= 0) {
                    dup2(null, STDIN_FILENO);
                    close(null);
                }
            }
            if (fds[1] >= 0) dup2(fds[1], STDOUT_FILENO);
            if (fds[0] >= 0) close(fds[0]);
            if (fds[1] >= 0) close(fds[1]);
            become_command(sh, command, &targets[i], program);
        }
        if (pid < 0) {
            fdprintf(STDERR_FILENO, "shell: fork: %s\n", strerror(errno));
        } else {
            pipeline.pids[pipeline.count] = pid;
            pipeline.reaped[pipeline.count] = false;
            pipeline.count++;
            if (i + 1 == count) pipeline.last = pid;
        }
        free(program);
        /* Only the children keep these. A builtin child that never reads its stdin
           closes the pipe on exit, so the writer gets SIGPIPE (`ls | type exit`). */
        if (previous >= 0) close(previous);
        if (fds[1] >= 0) close(fds[1]);
        previous = fds[0];
    }
    if (previous >= 0) close(previous);

    for (size_t i = 0; i < count; i++) free_targets(&targets[i]);
    free(targets);
    return pipeline;
}

static bool reap_if_done(Pipeline *pipeline, size_t i) {
    if (!pipeline->reaped[i]) {
        pid_t result = wait_for(pipeline->pids[i], WNOHANG);
        if (result == pipeline->pids[i] || (result < 0 && errno == ECHILD)) pipeline->reaped[i] = true;
    }
    return pipeline->reaped[i];
}

bool pipeline_finished(Pipeline *pipeline) {
    if (pipeline->last == 0) return true;
    for (size_t i = 0; i < pipeline->count; i++) {
        if (pipeline->pids[i] == pipeline->last) return reap_if_done(pipeline, i);
    }
    return true;
}

void stop_stragglers(Pipeline *pipeline) {
    for (size_t i = 0; i < pipeline->count; i++) {
        if (!reap_if_done(pipeline, i)) {
            kill(pipeline->pids[i], SIGTERM);
            wait_for(pipeline->pids[i], 0);
            pipeline->reaped[i] = true;
        }
    }
}

void wait_pipeline(Pipeline *pipeline) {
    for (size_t i = 0; i < pipeline->count; i++) {
        if (pipeline->pids[i] == pipeline->last && !pipeline->reaped[i]) {
            wait_for(pipeline->last, 0);
            pipeline->reaped[i] = true;
        }
    }
    /* `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
       head is gone on its next write. So the rest get a moment, then they're stopped. */
    struct timespec start, now, pause = {0, 2000000L};
    clock_gettime(CLOCK_MONOTONIC, &start);
    while (true) {
        bool all_done = true;
        for (size_t i = 0; i < pipeline->count; i++) all_done &= reap_if_done(pipeline, i);
        clock_gettime(CLOCK_MONOTONIC, &now);
        long elapsed = (now.tv_sec - start.tv_sec) * 1000000000L + (now.tv_nsec - start.tv_nsec);
        if (all_done || elapsed >= STRAGGLER_GRACE_NS) break;
        nanosleep(&pause, NULL);
    }
    stop_stragglers(pipeline);
}

void free_pipeline(Pipeline *pipeline) {
    free(pipeline->pids);
    free(pipeline->reaped);
    memset(pipeline, 0, sizeof *pipeline);
}

/* One above the newest job's number, so numbers free up as jobs finish. */
int add_job(Shell *sh, Pipeline pipeline, char *command) {
    int number = sh->job_count > 0 ? sh->jobs[sh->job_count - 1].number + 1 : 1;
    sh->jobs = xrealloc(sh->jobs, (sh->job_count + 1) * sizeof *sh->jobs);
    sh->jobs[sh->job_count++] = (Job){number, pipeline, command};
    return number;
}

/* Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished. */
void report_jobs(Shell *sh, int out, bool include_running) {
    size_t total = sh->job_count, kept = 0;
    for (size_t i = 0; i < total; i++) {
        Job job = sh->jobs[i];
        size_t from_newest = total - 1 - i;
        char marker = from_newest == 0 ? '+' : from_newest == 1 ? '-' : ' ';
        if (pipeline_finished(&job.pipeline)) {
            fdprintf(out, "[%d]%c  %-24s%s\n", job.number, marker, "Done", job.command);
            stop_stragglers(&job.pipeline);
            free_pipeline(&job.pipeline);
            free(job.command);
        } else {
            if (include_running) fdprintf(out, "[%d]%c  %-24s%s &\n", job.number, marker, "Running", job.command);
            sh->jobs[kept++] = job;
        }
    }
    sh->job_count = kept;
}
