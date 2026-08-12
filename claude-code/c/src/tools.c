#define _GNU_SOURCE
#include "tools.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "util.h"

#define BASH_TIMEOUT_SECONDS 120
#define MAX_OUTPUT 100000

static const char *PATH_DESCRIPTION = "Absolute path, or a path relative to the agent's current working directory.";

struct Tools {
    char *working_directory;
    LanguageServer *language_server; /* NULL when there's no server to keep in sync */
};

Tools *tools_new(const char *working_directory, LanguageServer *language_server) {
    Tools *tools = xmalloc(sizeof *tools);
    tools->working_directory = xstrdup(working_directory);
    tools->language_server = language_server;
    return tools;
}

void tools_free(Tools *tools) {
    if (!tools) return;
    free(tools->working_directory);
    free(tools);
}

void tools_add_specifications(const Tools *tools, cJSON *specifications) {
    cJSON *read = tools_function(specifications, "Read", "Read and return the contents of a file");
    tools_string_property(read, "file_path", PATH_DESCRIPTION);
    tools_required(read, "file_path", NULL);

    cJSON *write = tools_function(specifications, "Write", "Write content to a file");
    tools_string_property(write, "file_path", PATH_DESCRIPTION);
    tools_string_property(write, "content", "The content to write to the file");
    tools_required(write, "file_path", "content", NULL);

    cJSON *bash = tools_function(specifications, "Bash", "Execute a shell command");
    tools_string_property(bash, "command", "The command to execute");
    tools_required(bash, "command", NULL);

    if (tools->language_server) {
        cJSON *lsp = tools_function(specifications, "LSP",
                "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.");
        cJSON *properties = cJSON_GetObjectItemCaseSensitive(lsp, "properties");
        cJSON *operation = cJSON_AddObjectToObject(properties, "operation");
        cJSON_AddStringToObject(operation, "type", "string");
        cJSON *operations = cJSON_AddArrayToObject(operation, "enum");
        cJSON_AddItemToArray(operations, cJSON_CreateString("goToDefinition"));
        cJSON_AddItemToArray(operations, cJSON_CreateString("findReferences"));
        tools_string_property(lsp, "filePath", PATH_DESCRIPTION);
        cJSON *line = cJSON_AddObjectToObject(properties, "line");
        cJSON_AddStringToObject(line, "type", "integer");
        cJSON_AddNumberToObject(line, "minimum", 1);
        cJSON_AddStringToObject(line, "description", "1-based line number of the symbol.");
        cJSON *character = cJSON_AddObjectToObject(properties, "character");
        cJSON_AddStringToObject(character, "type", "integer");
        cJSON_AddNumberToObject(character, "minimum", 1);
        cJSON_AddStringToObject(character, "description",
                "1-based character offset in UTF-16 code units (same as character count for ASCII).");
        tools_required(lsp, "operation", "filePath", "line", "character", NULL);
    }
}

cJSON *tools_function(cJSON *specifications, const char *name, const char *description) {
    cJSON *tool = cJSON_CreateObject();
    cJSON_AddStringToObject(tool, "type", "function");
    cJSON *function = cJSON_AddObjectToObject(tool, "function");
    cJSON_AddStringToObject(function, "name", name);
    cJSON_AddStringToObject(function, "description", description);
    cJSON *parameters = cJSON_AddObjectToObject(function, "parameters");
    cJSON_AddStringToObject(parameters, "type", "object");
    cJSON_AddObjectToObject(parameters, "properties");
    cJSON_AddItemToArray(specifications, tool);
    return parameters;
}

void tools_string_property(cJSON *parameters, const char *name, const char *description) {
    cJSON *property = cJSON_AddObjectToObject(cJSON_GetObjectItemCaseSensitive(parameters, "properties"), name);
    cJSON_AddStringToObject(property, "type", "string");
    cJSON_AddStringToObject(property, "description", description);
}

void tools_required(cJSON *parameters, ...) {
    cJSON *required = cJSON_AddArrayToObject(parameters, "required");
    va_list names;
    va_start(names, parameters);
    const char *name;
    while ((name = va_arg(names, const char *)) != NULL) {
        cJSON_AddItemToArray(required, cJSON_CreateString(name));
    }
    va_end(names);
}

char *tools_text(const cJSON *arguments, const char *field, char **error) {
    const cJSON *value = cJSON_IsObject(arguments) ? cJSON_GetObjectItemCaseSensitive(arguments, field) : NULL;
    if (!value || cJSON_IsNull(value)) {
        *error = xasprintf("missing required argument: %s", field);
        return NULL;
    }
    return cJSON_IsString(value) ? xstrdup(value->valuestring) : json_to_string(value);
}

/* Path.normalize(): drops "." and empty names, and folds "name/..". The path is absolute. */
static char *normalize_path(const char *path) {
    size_t length = strlen(path);
    const char **starts = xmalloc((length + 1) * sizeof *starts);
    size_t *lengths = xmalloc((length + 1) * sizeof *lengths);
    size_t count = 0;
    size_t i = 0;
    while (i < length) {
        while (i < length && path[i] == '/') i++;
        size_t start = i;
        while (i < length && path[i] != '/') i++;
        size_t name_length = i - start;
        if (name_length == 0 || (name_length == 1 && path[start] == '.')) continue;
        if (name_length == 2 && path[start] == '.' && path[start + 1] == '.') {
            if (count > 0) count--; /* at the root, ".." has nowhere to go */
            continue;
        }
        starts[count] = path + start;
        lengths[count] = name_length;
        count++;
    }
    StrBuf normalized;
    sb_init(&normalized);
    for (size_t k = 0; k < count; k++) {
        sb_append_char(&normalized, '/');
        sb_append_n(&normalized, starts[k], lengths[k]);
    }
    if (count == 0) sb_append_char(&normalized, '/');
    free(starts);
    free(lengths);
    return sb_finish(&normalized);
}

/* workingDirectory.resolve(argument).normalize() */
static char *path_argument(const Tools *tools, const cJSON *arguments, const char *field, char **error) {
    char *text = tools_text(arguments, field, error);
    if (!text) return NULL;
    char *joined = text[0] == '/' ? xstrdup(text) : xasprintf("%s/%s", tools->working_directory, text);
    free(text);
    char *normalized = normalize_path(joined);
    free(joined);
    return normalized;
}

/* The contents exactly as they are, so the model can quote them. */
static char *read_tool(const char *file, char **error) {
    size_t length;
    int error_number;
    char *content = read_file(file, &length, &error_number, error);
    if (!content) {
        if (error_number == ENOENT) {
            free(*error);
            *error = NULL;
            return xasprintf("Error: file not found: %s", file);
        }
        return NULL;
    }
    const char *malformed = utf8_check(content, length);
    if (malformed) {
        free(content);
        *error = xstrdup(malformed);
        return NULL;
    }
    return content;
}

/* Files.createDirectories */
static int create_directories(const char *directory, char **error) {
    char *path = xstrdup(directory);
    for (char *p = path + 1;; p++) {
        if (*p == '/' || *p == '\0') {
            char saved = *p;
            *p = '\0';
            if (mkdir(path, 0777) != 0 && errno != EEXIST) {
                *error = java_io_message(path, errno);
                free(path);
                return -1;
            }
            struct stat info;
            if (stat(path, &info) != 0 || !S_ISDIR(info.st_mode)) {
                *error = java_io_message(path, EEXIST);
                free(path);
                return -1;
            }
            *p = saved;
            if (saved == '\0') break;
        }
    }
    free(path);
    return 0;
}

static char *write_tool(Tools *tools, const char *file, const char *content, char **error) {
    const char *slash = strrchr(file, '/');
    if (slash && slash != file) {
        char *parent = xstrndup(file, (size_t)(slash - file));
        int created = create_directories(parent, error);
        free(parent);
        if (created != 0) return NULL;
    }
    FILE *out = fopen(file, "wb");
    if (!out) {
        *error = java_io_message(file, errno);
        return NULL;
    }
    size_t length = strlen(content);
    size_t written = fwrite(content, 1, length, out);
    int write_error = written != length ? errno : 0;
    if (fclose(out) != 0 && write_error == 0) write_error = errno;
    if (write_error != 0) {
        *error = java_io_message(file, write_error);
        return NULL;
    }
    /* The file is saved first, so the server is told about what's really on disk. */
    if (tools->language_server && language_server_file_written(tools->language_server, file, content, error) != 0) {
        return NULL;
    }
    return xasprintf("Wrote %zu bytes to %s", length, file);
}

static long long now_milliseconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long long)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static char *truncate_output(const char *output) {
    size_t units = utf16_length(output);
    if (units <= MAX_OUTPUT) return xstrdup(output);
    size_t bytes = utf16_prefix_bytes(output, MAX_OUTPUT);
    return xasprintf("%.*s\n... (output truncated, %zu more characters)", (int)bytes, output, units - MAX_OUTPUT);
}

/* Reads what's available. Returns false once the pipe is closed. */
static bool drain(int fd, StrBuf *output) {
    char chunk[65536];
    ssize_t got = read(fd, chunk, sizeof chunk);
    if (got > 0) {
        sb_append_n(output, chunk, (size_t)got);
        return true;
    }
    return got < 0 && (errno == EINTR || errno == EAGAIN);
}

static int exit_code(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

/* Runs the command with bash in the working directory. stdout and stderr come back together. */
static char *bash_tool(const Tools *tools, const char *command, char **error) {
    int output_pipe[2];
    int failure_pipe[2]; /* tells us if bash couldn't be started */
    if (pipe2(output_pipe, O_CLOEXEC) != 0) {
        *error = xasprintf("Cannot run program \"bash\": %s", strerror(errno));
        return NULL;
    }
    if (pipe2(failure_pipe, O_CLOEXEC) != 0) {
        *error = xasprintf("Cannot run program \"bash\": %s", strerror(errno));
        close(output_pipe[0]);
        close(output_pipe[1]);
        return NULL;
    }
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    if (pid < 0) {
        *error = xasprintf("Cannot run program \"bash\": %s", strerror(errno));
        close(output_pipe[0]);
        close(output_pipe[1]);
        close(failure_pipe[0]);
        close(failure_pipe[1]);
        return NULL;
    }
    if (pid == 0) {
        /* Commands can't wait on our stdin. */
        int null_device = open("/dev/null", O_RDONLY);
        if (null_device >= 0) dup2(null_device, STDIN_FILENO);
        dup2(output_pipe[1], STDOUT_FILENO);
        dup2(output_pipe[1], STDERR_FILENO);
        if (chdir(tools->working_directory) == 0) {
            execlp("bash", "bash", "-c", command, (char *)NULL);
        }
        int failure = errno;
        ssize_t ignored = write(failure_pipe[1], &failure, sizeof failure);
        (void)ignored;
        _exit(127);
    }
    close(output_pipe[1]);
    close(failure_pipe[1]);
    int failure;
    ssize_t got = read(failure_pipe[0], &failure, sizeof failure);
    close(failure_pipe[0]);
    if (got == (ssize_t)sizeof failure) {
        waitpid(pid, NULL, 0);
        close(output_pipe[0]);
        *error = xasprintf("Cannot run program \"bash\" (in directory \"%s\"): error=%d, %s",
                           tools->working_directory, failure, strerror(failure));
        return NULL;
    }

    int fd = output_pipe[0];
    StrBuf output;
    sb_init(&output);
    long long deadline = now_milliseconds() + BASH_TIMEOUT_SECONDS * 1000LL;
    bool open_pipe = true;
    bool exited = false;
    int status = 0;
    while (open_pipe || !exited) {
        if (!exited && waitpid(pid, &status, WNOHANG) == pid) exited = true;
        if (!open_pipe && exited) break;
        long long remaining = deadline - now_milliseconds();
        if (!exited && remaining <= 0) {
            /* Out of time: kill bash, and keep its output only if the pipe closes soon after. */
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            long long grace = now_milliseconds() + 1000;
            while (open_pipe) {
                long long left = grace - now_milliseconds();
                if (left <= 0) break;
                struct pollfd ready = {fd, POLLIN, 0};
                if (poll(&ready, 1, (int)left) > 0) open_pipe = drain(fd, &output);
            }
            close(fd);
            char *text = utf8_sanitize(open_pipe ? "" : output.data ? output.data : "", open_pipe ? 0 : output.length);
            sb_free(&output);
            char *truncated = truncate_output(text);
            free(text);
            char *result = xasprintf("%s\nError: command timed out after %d seconds", truncated, BASH_TIMEOUT_SECONDS);
            free(truncated);
            return result;
        }
        if (open_pipe) {
            /* Once bash has exited, wait as long as it takes for whatever still holds the pipe. */
            int timeout = exited ? -1 : (int)(remaining < 50 ? remaining : 50);
            struct pollfd ready = {fd, POLLIN, 0};
            if (poll(&ready, 1, timeout) > 0) open_pipe = drain(fd, &output);
        } else {
            struct timespec pause = {0, 10 * 1000000L};
            nanosleep(&pause, NULL);
        }
    }
    close(fd);

    char *text = utf8_sanitize(output.data ? output.data : "", output.length);
    sb_free(&output);
    char *result = truncate_output(text);
    free(text);
    int code = exit_code(status);
    if (code == 0) return result;
    const char *separator = result[0] == '\0' || ends_with(result, "\n") ? "" : "\n";
    char *with_code = xasprintf("%s%sExit code: %d", result, separator, code);
    free(result);
    return with_code;
}

static char *lowercase(const char *text) {
    char *lower = xstrdup(text);
    for (char *p = lower; *p; p++) *p = (char)tolower((unsigned char)*p);
    return lower;
}

char *tools_run(Tools *tools, const char *name, const cJSON *arguments, bool *handled, char **error) {
    *handled = true;
    char *tool = lowercase(name);
    char *result = NULL;
    if (strcmp(tool, "read") == 0) {
        char *file = path_argument(tools, arguments, "file_path", error);
        if (file) result = read_tool(file, error);
        free(file);
    } else if (strcmp(tool, "write") == 0) {
        char *file = path_argument(tools, arguments, "file_path", error);
        char *content = file ? tools_text(arguments, "content", error) : NULL;
        if (content) result = write_tool(tools, file, content, error);
        free(file);
        free(content);
    } else if (strcmp(tool, "bash") == 0) {
        char *command = tools_text(arguments, "command", error);
        if (command) result = bash_tool(tools, command, error);
        free(command);
    } else if (strcmp(tool, "lsp") == 0) {
        if (!tools->language_server) {
            result = xstrdup("Error: no language server is configured");
        } else {
            char *operation = tools_text(arguments, "operation", error);
            char *file = operation ? path_argument(tools, arguments, "filePath", error) : NULL;
            if (file) {
                const cJSON *line = cJSON_IsObject(arguments) ? cJSON_GetObjectItemCaseSensitive(arguments, "line") : NULL;
                const cJSON *character =
                        cJSON_IsObject(arguments) ? cJSON_GetObjectItemCaseSensitive(arguments, "character") : NULL;
                result = language_server_navigate(tools->language_server, operation, file,
                                                  json_as_int(line, 0), json_as_int(character, 0), error);
            }
            free(operation);
            free(file);
        }
    } else {
        *handled = false;
    }
    free(tool);
    return result;
}
