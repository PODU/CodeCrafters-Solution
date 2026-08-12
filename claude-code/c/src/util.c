#define _GNU_SOURCE
#include "util.h"

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void out_of_memory(void) {
    fprintf(stderr, "Error: out of memory\n");
    exit(1);
}

void *xmalloc(size_t size) {
    void *pointer = malloc(size ? size : 1);
    if (!pointer) out_of_memory();
    return pointer;
}

void *xrealloc(void *pointer, size_t size) {
    void *next = realloc(pointer, size ? size : 1);
    if (!next) out_of_memory();
    return next;
}

char *xstrdup(const char *text) {
    return xstrndup(text, strlen(text));
}

char *xstrndup(const char *text, size_t length) {
    char *copy = xmalloc(length + 1);
    memcpy(copy, text, length);
    copy[length] = '\0';
    return copy;
}

char *xasprintf(const char *format, ...) {
    StrBuf buffer;
    sb_init(&buffer);
    va_list arguments;
    va_start(arguments, format);
    va_list copy;
    va_copy(copy, arguments);
    int needed = vsnprintf(NULL, 0, format, copy);
    va_end(copy);
    if (needed > 0) {
        buffer.data = xrealloc(buffer.data, (size_t)needed + 1);
        buffer.capacity = (size_t)needed + 1;
        vsnprintf(buffer.data, (size_t)needed + 1, format, arguments);
        buffer.length = (size_t)needed;
    }
    va_end(arguments);
    return sb_finish(&buffer);
}

void sb_init(StrBuf *buffer) {
    buffer->data = NULL;
    buffer->length = 0;
    buffer->capacity = 0;
}

static void sb_reserve(StrBuf *buffer, size_t extra) {
    size_t needed = buffer->length + extra + 1;
    if (needed <= buffer->capacity) return;
    size_t capacity = buffer->capacity ? buffer->capacity : 64;
    while (capacity < needed) capacity *= 2;
    buffer->data = xrealloc(buffer->data, capacity);
    buffer->capacity = capacity;
}

void sb_append_n(StrBuf *buffer, const char *text, size_t length) {
    sb_reserve(buffer, length);
    memcpy(buffer->data + buffer->length, text, length);
    buffer->length += length;
    buffer->data[buffer->length] = '\0';
}

void sb_append(StrBuf *buffer, const char *text) {
    sb_append_n(buffer, text, strlen(text));
}

void sb_append_char(StrBuf *buffer, char c) {
    sb_append_n(buffer, &c, 1);
}

void sb_appendf(StrBuf *buffer, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    va_list copy;
    va_copy(copy, arguments);
    int needed = vsnprintf(NULL, 0, format, copy);
    va_end(copy);
    if (needed > 0) {
        sb_reserve(buffer, (size_t)needed);
        vsnprintf(buffer->data + buffer->length, (size_t)needed + 1, format, arguments);
        buffer->length += (size_t)needed;
    }
    va_end(arguments);
}

char *sb_finish(StrBuf *buffer) {
    char *text = buffer->data ? buffer->data : xstrdup("");
    sb_init(buffer);
    return text;
}

void sb_free(StrBuf *buffer) {
    free(buffer->data);
    sb_init(buffer);
}

long utf8_decode(const char *text, size_t available, size_t *consumed) {
    const unsigned char *s = (const unsigned char *)text;
    *consumed = 1;
    if (available == 0) return -1;
    unsigned char lead = s[0];
    if (lead < 0x80) return lead;
    size_t length;
    long code_point;
    long minimum;
    if (lead >= 0xC2 && lead <= 0xDF) {
        length = 2; code_point = lead & 0x1F; minimum = 0x80;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        length = 3; code_point = lead & 0x0F; minimum = 0x800;
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        length = 4; code_point = lead & 0x07; minimum = 0x10000;
    } else {
        return -1;
    }
    for (size_t i = 1; i < length; i++) {
        if (i >= available || (s[i] & 0xC0) != 0x80) {
            *consumed = i;
            return -1;
        }
        code_point = (code_point << 6) | (s[i] & 0x3F);
    }
    if (code_point < minimum || code_point > 0x10FFFF || (code_point >= 0xD800 && code_point <= 0xDFFF)) {
        *consumed = 1;
        return -1;
    }
    *consumed = length;
    return code_point;
}

const char *utf8_check(const char *data, size_t length) {
    static char message[64];
    size_t i = 0;
    while (i < length) {
        size_t consumed;
        if (utf8_decode(data + i, length - i, &consumed) < 0) {
            snprintf(message, sizeof message, "Input length = %zu", consumed);
            return message;
        }
        i += consumed;
    }
    return NULL;
}

char *utf8_sanitize(const char *data, size_t length) {
    StrBuf out;
    sb_init(&out);
    size_t i = 0;
    while (i < length) {
        size_t consumed;
        if (utf8_decode(data + i, length - i, &consumed) < 0) {
            sb_append(&out, "\xEF\xBF\xBD");
        } else {
            sb_append_n(&out, data + i, consumed);
        }
        i += consumed;
    }
    return sb_finish(&out);
}

size_t utf16_length(const char *text) {
    size_t units = 0;
    size_t length = strlen(text);
    size_t i = 0;
    while (i < length) {
        size_t consumed;
        long code_point = utf8_decode(text + i, length - i, &consumed);
        units += code_point >= 0x10000 ? 2 : 1;
        i += consumed;
    }
    return units;
}

size_t utf16_prefix_bytes(const char *text, size_t units) {
    size_t length = strlen(text);
    size_t i = 0;
    size_t counted = 0;
    while (i < length) {
        size_t consumed;
        long code_point = utf8_decode(text + i, length - i, &consumed);
        size_t width = code_point >= 0x10000 ? 2 : 1;
        if (counted + width > units) break;
        counted += width;
        i += consumed;
    }
    return i;
}

/* Whitespace as java.lang.Character.isWhitespace sees it. */

bool is_java_whitespace(long c) {
    return (c >= 0x09 && c <= 0x0D) || (c >= 0x1C && c <= 0x20) || c == 0x1680
           || (c >= 0x2000 && c <= 0x2006) || (c >= 0x2008 && c <= 0x200A)
           || c == 0x2028 || c == 0x2029 || c == 0x205F || c == 0x3000;
}

bool is_regex_space(char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\x0B' || c == '\f' || c == '\r';
}

/* The length of the whitespace code point at text, or 0 if there isn't one. */
static size_t whitespace_at(const char *text, size_t available) {
    size_t consumed;
    long code_point = utf8_decode(text, available, &consumed);
    return code_point >= 0 && is_java_whitespace(code_point) ? consumed : 0;
}

const char *skip_leading_whitespace(const char *text) {
    size_t length = strlen(text);
    size_t i = 0;
    size_t width;
    while (i < length && (width = whitespace_at(text + i, length - i)) > 0) i += width;
    return text + i;
}

size_t leading_whitespace_count(const char *text) {
    size_t length = strlen(text);
    size_t i = 0;
    size_t count = 0;
    size_t width;
    while (i < length && (width = whitespace_at(text + i, length - i)) > 0) {
        i += width;
        count++;
    }
    return count;
}

const char *skip_code_points(const char *text, size_t count) {
    size_t length = strlen(text);
    size_t i = 0;
    while (count-- > 0 && i < length) {
        size_t consumed;
        utf8_decode(text + i, length - i, &consumed);
        i += consumed;
    }
    return text + i;
}

bool is_blank(const char *text) {
    return *skip_leading_whitespace(text) == '\0';
}

char *jstrip_n(const char *text, size_t length) {
    size_t start = 0;
    size_t width;
    while (start < length && (width = whitespace_at(text + start, length - start)) > 0) start += width;
    /* Walk forward, remembering where the last non-whitespace code point ended. */
    size_t end = start;
    size_t i = start;
    while (i < length) {
        size_t consumed;
        long code_point = utf8_decode(text + i, length - i, &consumed);
        i += consumed;
        if (code_point < 0 || !is_java_whitespace(code_point)) end = i;
    }
    return xstrndup(text + start, end - start);
}

char *jstrip(const char *text) {
    return jstrip_n(text, strlen(text));
}

bool starts_with(const char *text, const char *prefix) {
    return strncmp(text, prefix, strlen(prefix)) == 0;
}

bool ends_with(const char *text, const char *suffix) {
    size_t length = strlen(text);
    size_t suffix_length = strlen(suffix);
    return length >= suffix_length && memcmp(text + length - suffix_length, suffix, suffix_length) == 0;
}

bool equals_ignore_case(const char *a, const char *b) {
    if (!a || !b) return false;
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        a++;
        b++;
    }
    return *a == *b;
}

char *java_io_message(const char *path, int error_number) {
    switch (error_number) {
        case ENOENT:   /* NoSuchFileException */
        case EACCES:   /* AccessDeniedException */
        case EPERM:
        case EEXIST:   /* FileAlreadyExistsException */
            return xstrdup(path);
        default:       /* FileSystemException with a reason */
            return xasprintf("%s: %s", path, strerror(error_number));
    }
}

char *read_file(const char *path, size_t *length, int *error_number, char **error) {
    FILE *file = fopen(path, "rb");
    if (!file) {
        *error_number = errno;
        *error = java_io_message(path, errno);
        return NULL;
    }
    StrBuf content;
    sb_init(&content);
    char chunk[65536];
    size_t got;
    while ((got = fread(chunk, 1, sizeof chunk, file)) > 0) {
        sb_append_n(&content, chunk, got);
    }
    if (ferror(file)) {
        /* Reading a directory fails here, with a plain IOException("Is a directory"). */
        *error_number = errno;
        *error = xstrdup(strerror(errno));
        fclose(file);
        sb_free(&content);
        return NULL;
    }
    fclose(file);
    if (length) *length = content.length;
    return sb_finish(&content);
}

const char *file_name(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static char *number_text(const cJSON *node) {
    double value = node->valuedouble;
    if (value > -1e15 && value < 1e15 && value == (double)(long long)value) {
        return xasprintf("%.0f", value);
    }
    return xasprintf("%.17g", value);
}

char *json_as_text(const cJSON *node) {
    if (!node) return xstrdup("");                     /* MissingNode */
    if (cJSON_IsString(node)) return xstrdup(node->valuestring);
    if (cJSON_IsNumber(node)) return number_text(node);
    if (cJSON_IsTrue(node)) return xstrdup("true");
    if (cJSON_IsFalse(node)) return xstrdup("false");
    if (cJSON_IsNull(node)) return xstrdup("null");
    return xstrdup("");                                /* objects and arrays */
}

char *json_as_text_or(const cJSON *node, const char *fallback) {
    if (!node || cJSON_IsNull(node)) return xstrdup(fallback);
    return json_as_text(node);
}

char *json_to_string(const cJSON *node) {
    char *printed = cJSON_PrintUnformatted(node);
    if (!printed) return xstrdup("");
    char *copy = xstrdup(printed);
    cJSON_free(printed);
    return copy;
}

/* Java's (int) cast: NaN is 0, and out-of-range values saturate. */
static int java_int(double value) {
    if (isnan(value)) return 0;
    if (value >= 2147483647.0) return 2147483647;
    if (value <= -2147483648.0) return -2147483647 - 1;
    return (int)value;
}

int json_as_int(const cJSON *node, int fallback) {
    if (!node) return fallback;
    if (cJSON_IsNumber(node)) return java_int(node->valuedouble);
    if (cJSON_IsTrue(node)) return 1;
    if (cJSON_IsFalse(node)) return 0;
    if (cJSON_IsString(node)) {
        char *stripped = jstrip(node->valuestring);
        char *end;
        errno = 0;
        double value = strtod(stripped, &end);
        bool parsed = *stripped && *end == '\0' && errno == 0;
        free(stripped);
        return parsed ? java_int(value) : fallback;
    }
    return fallback;
}
