#define _GNU_SOURCE
#include "routes.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "util.h"

/**
 * Resolves "." and ".." in an absolute path and drops repeated slashes, the way
 * Java's Path.normalize does. It works on the text alone, without touching the disk.
 */
static char *normalize(const char *path) {
    char *normalized = xmalloc(strlen(path) + 2);
    size_t length = 0;
    const char *cursor = path;
    while (*cursor != '\0') {
        while (*cursor == '/') {
            cursor++;
        }
        const char *component = cursor;
        while (*cursor != '\0' && *cursor != '/') {
            cursor++;
        }
        size_t component_length = (size_t) (cursor - component);
        if (component_length == 0 || (component_length == 1 && component[0] == '.')) {
            continue;
        }
        if (component_length == 2 && component[0] == '.' && component[1] == '.') {
            while (length > 0 && normalized[length - 1] != '/') {
                length--;
            }
            if (length > 0) {
                length--; // and the slash before it
            }
            continue;
        }
        normalized[length++] = '/';
        memcpy(normalized + length, component, component_length);
        length += component_length;
    }
    if (length == 0) {
        normalized[length++] = '/';
    }
    normalized[length] = '\0';
    return normalized;
}

/** Joins a relative path onto a directory, or returns a copy of path if it's already absolute. */
static char *join(const char *directory, const char *path) {
    if (path[0] == '/') {
        return xstrndup(path, strlen(path));
    }
    size_t directory_length = strlen(directory);
    size_t path_length = strlen(path);
    char *joined = xmalloc(directory_length + 1 + path_length + 1);
    memcpy(joined, directory, directory_length);
    joined[directory_length] = '/';
    memcpy(joined + directory_length + 1, path, path_length + 1);
    return joined;
}

void routes_init(Routes *routes, const char *directory) {
    if (directory == NULL) {
        routes->directory = NULL;
        return;
    }
    char *working_directory = getcwd(NULL, 0);
    if (working_directory == NULL) {
        perror("getcwd");
        exit(1);
    }
    char *absolute = join(working_directory, directory);
    routes->directory = normalize(absolute);
    free(absolute);
    free(working_directory);
}

static int hex_digit(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

/** Turns %2F and friends back into bytes. Returns NULL if an escape is broken. */
static char *percent_decode(const char *text, size_t length, size_t *decoded_length) {
    char *out = xmalloc(length + 1);
    size_t out_length = 0;
    for (size_t i = 0; i < length; i++) {
        if (text[i] == '%') {
            int high = i + 2 < length ? hex_digit(text[i + 1]) : -1;
            int low = i + 2 < length ? hex_digit(text[i + 2]) : -1;
            if (high < 0 || low < 0) {
                free(out);
                return NULL;
            }
            out[out_length++] = (char) (high << 4 | low);
            i += 2;
        } else {
            out[out_length++] = text[i];
        }
    }
    out[out_length] = '\0';
    *decoded_length = out_length;
    return out;
}

/**
 * Maps a name from the URL to a file in the directory. Returns NULL for
 * names that would escape it, like "../../etc/passwd".
 */
static char *resolve(const Routes *routes, const char *name, size_t name_length) {
    size_t decoded_length;
    char *decoded = percent_decode(name, name_length, &decoded_length);
    if (decoded == NULL || decoded_length == 0 || memchr(decoded, '\0', decoded_length) != NULL) {
        free(decoded);
        return NULL;
    }
    char *joined = join(routes->directory, decoded);
    char *file = normalize(joined);
    free(joined);
    free(decoded);

    // Strictly inside: the directory, then a slash, then at least one more character.
    size_t directory_length = strlen(routes->directory);
    bool inside = strcmp(routes->directory, "/") == 0
            ? file[1] != '\0'
            : strncmp(file, routes->directory, directory_length) == 0 && file[directory_length] == '/';
    if (!inside) {
        free(file);
        return NULL;
    }
    return file;
}

static bool read_file(const Routes *routes, const char *name, size_t name_length, Response *response) {
    char *file = resolve(routes, name, name_length);
    struct stat info;
    if (file == NULL || stat(file, &info) != 0 || !S_ISREG(info.st_mode)) {
        free(file);
        response_init(response, 404);
        return true;
    }
    int fd = open(file, O_RDONLY);
    free(file);
    if (fd < 0) {
        if (errno == ENOENT) { // deleted just now
            response_init(response, 404);
            return true;
        }
        return false;
    }

    size_t capacity = (size_t) info.st_size + 1;
    unsigned char *content = xmalloc(capacity);
    size_t length = 0;
    while (true) {
        if (length == capacity) {
            capacity *= 2;
            content = xrealloc(content, capacity);
        }
        ssize_t got = read(fd, content + length, capacity - length);
        if (got < 0) {
            if (errno == EINTR) {
                continue;
            }
            int error = errno;
            free(content);
            close(fd);
            errno = error;
            return false;
        }
        if (got == 0) {
            break;
        }
        length += (size_t) got;
    }
    close(fd);
    response_init(response, 200);
    response_body(response, "application/octet-stream", content, length);
    return true;
}

static bool is_directory(const char *path) {
    struct stat info;
    return stat(path, &info) == 0 && S_ISDIR(info.st_mode);
}

/** Like mkdir -p on everything before the last slash. Folders that already exist are fine. */
static bool create_parent_directories(char *file) {
    char *last = strrchr(file, '/');
    for (char *slash = strchr(file + 1, '/'); slash != NULL && slash <= last; slash = strchr(slash + 1, '/')) {
        *slash = '\0';
        bool ok = mkdir(file, 0777) == 0 || (errno == EEXIST && is_directory(file));
        if (!ok && errno == EEXIST) {
            errno = ENOTDIR; // it exists, but as a file
        }
        *slash = '/';
        if (!ok) {
            return false;
        }
    }
    return true;
}

static bool write_contents(const char *file, const unsigned char *content, size_t length) {
    int fd = open(file, O_WRONLY | O_CREAT | O_TRUNC, 0666);
    if (fd < 0) {
        return false;
    }
    while (length > 0) {
        ssize_t written = write(fd, content, length);
        if (written < 0) {
            if (errno == EINTR) {
                continue;
            }
            int error = errno;
            close(fd);
            errno = error;
            return false;
        }
        content += written;
        length -= (size_t) written;
    }
    return close(fd) == 0;
}

static bool write_file(const Routes *routes, const char *name, size_t name_length,
        const unsigned char *content, size_t content_length, Response *response) {
    char *file = resolve(routes, name, name_length);
    if (file == NULL || is_directory(file)) {
        free(file);
        response_init(response, 403);
        return true;
    }
    bool ok = create_parent_directories(file) && write_contents(file, content, content_length);
    int error = errno;
    free(file);
    if (!ok) {
        errno = error;
        return false;
    }
    response_init(response, 201);
    return true;
}

static void not_allowed(Response *response, const char *allowed) {
    response_init(response, 405);
    response_header(response, "Allow", allowed);
}

static bool path_is(const char *path, size_t length, const char *expected) {
    return length == strlen(expected) && strncmp(path, expected, length) == 0;
}

static bool path_starts_with(const char *path, size_t length, const char *prefix) {
    size_t prefix_length = strlen(prefix);
    return length >= prefix_length && strncmp(path, prefix, prefix_length) == 0;
}

bool routes_handle(const Routes *routes, const Request *request, Response *response) {
    response_init(response, 404);
    const char *path = request->target;
    size_t length = request_path_length(request);
    bool get = strcmp(request->method, "GET") == 0 || strcmp(request->method, "HEAD") == 0;

    if (path_is(path, length, "/")) {
        if (get) {
            response_init(response, 200);
        } else {
            not_allowed(response, "GET, HEAD");
        }
        return true;
    }
    if (path_starts_with(path, length, "/echo/")) {
        if (get) {
            response_text(response, path + strlen("/echo/"), length - strlen("/echo/"));
        } else {
            not_allowed(response, "GET, HEAD");
        }
        return true;
    }
    if (path_is(path, length, "/user-agent")) {
        if (!get) {
            not_allowed(response, "GET, HEAD");
            return true;
        }
        const char *user_agent = request_header(request, "User-Agent");
        if (user_agent == NULL) {
            user_agent = "";
        }
        response_text(response, user_agent, strlen(user_agent));
        return true;
    }
    if (path_starts_with(path, length, "/files/") && routes->directory != NULL) {
        const char *name = path + strlen("/files/");
        size_t name_length = length - strlen("/files/");
        if (get) {
            return read_file(routes, name, name_length, response);
        }
        if (strcmp(request->method, "POST") == 0) {
            return write_file(routes, name, name_length, request->body, request->body_length, response);
        }
        not_allowed(response, "GET, HEAD, POST");
        return true;
    }
    return true;
}

/**
 * Whether a q value like "0.8" is above 0. Anything that doesn't parse as a
 * number counts as a refusal, and so do "inf" and "nan", which Java's parser
 * rejects once they're lower-cased.
 */
static bool positive_q(const char *text) {
    if (strpbrk(text, "in") != NULL) {
        return false;
    }
    char *end;
    double q = strtod(text, &end);
    if (end == text) {
        return false;
    }
    while (*end != '\0' && (unsigned char) *end <= ' ') {
        end++;
    }
    return *end == '\0' && q > 0;
}

/** If entry (one comma-separated part of Accept-Encoding) is gzip, decides *accepted and returns true. */
static bool gzip_entry(const char *entry, bool *accepted) {
    char *coding = strip_copy(entry, strcspn(entry, ";"));
    ascii_lower(coding);
    bool is_gzip = strcmp(coding, "gzip") == 0;
    free(coding);
    if (!is_gzip) {
        return false;
    }
    *accepted = true;
    for (const char *semicolon = strchr(entry, ';'); semicolon != NULL; semicolon = strchr(semicolon + 1, ';')) {
        char *parameter = strip_copy(semicolon + 1, strcspn(semicolon + 1, ";"));
        ascii_lower(parameter);
        bool is_q = strncmp(parameter, "q=", 2) == 0;
        if (is_q) {
            *accepted = positive_q(parameter + 2);
        }
        free(parameter);
        if (is_q) {
            break;
        }
    }
    return true;
}

bool routes_accepts_gzip(const Request *request) {
    const char *accepted = request_header(request, "Accept-Encoding");
    if (accepted == NULL) {
        return false;
    }
    char *entries = xstrndup(accepted, strlen(accepted));
    bool result = false;
    char *entry = entries;
    while (entry != NULL) {
        char *comma = strchr(entry, ',');
        if (comma != NULL) {
            *comma = '\0';
        }
        if (gzip_entry(entry, &result)) {
            break;
        }
        entry = comma == NULL ? NULL : comma + 1;
    }
    free(entries);
    return result;
}
