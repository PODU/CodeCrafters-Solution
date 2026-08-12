#include "frontmatter.h"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include "util.h"

typedef struct {
    char **items;
    size_t count;
} Lines;

/* String.lines(): splits on \n, \r and \r\n, without a trailing empty line. */
static Lines split_lines(const char *text) {
    Lines lines = {NULL, 0};
    size_t capacity = 0;
    const char *start = text;
    const char *p = text;
    while (*p) {
        if (*p == '\n' || *p == '\r') {
            if (lines.count == capacity) {
                capacity = capacity ? capacity * 2 : 16;
                lines.items = xrealloc(lines.items, capacity * sizeof *lines.items);
            }
            lines.items[lines.count++] = xstrndup(start, (size_t)(p - start));
            if (*p == '\r' && p[1] == '\n') p++;
            p++;
            start = p;
        } else {
            p++;
        }
    }
    if (p > start) {
        if (lines.count == capacity) {
            capacity = capacity ? capacity + 1 : 1;
            lines.items = xrealloc(lines.items, capacity * sizeof *lines.items);
        }
        lines.items[lines.count++] = xstrndup(start, (size_t)(p - start));
    }
    return lines;
}

static void free_lines(Lines *lines) {
    for (size_t i = 0; i < lines->count; i++) free(lines->items[i]);
    free(lines->items);
}

/* line.strip().equals("---") */
static bool is_fence(const char *line) {
    char *stripped = jstrip(line);
    bool fence = strcmp(stripped, "---") == 0;
    free(stripped);
    return fence;
}

static bool starts_with_whitespace(const char *line) {
    size_t consumed;
    long code_point = utf8_decode(line, strlen(line), &consumed);
    return code_point >= 0 && is_java_whitespace(code_point);
}

static void put(Frontmatter *frontmatter, size_t *capacity, char *key, char *value) {
    for (size_t i = 0; i < frontmatter->field_count; i++) {
        if (strcmp(frontmatter->fields[i].key, key) == 0) {
            /* Like a LinkedHashMap: a repeated key keeps its place and takes the new value. */
            free(frontmatter->fields[i].value);
            frontmatter->fields[i].value = value;
            free(key);
            return;
        }
    }
    if (frontmatter->field_count == *capacity) {
        *capacity = *capacity ? *capacity * 2 : 8;
        frontmatter->fields = xrealloc(frontmatter->fields, *capacity * sizeof *frontmatter->fields);
    }
    frontmatter->fields[frontmatter->field_count].key = key;
    frontmatter->fields[frontmatter->field_count].value = value;
    frontmatter->field_count++;
}

/* Plain and quoted values can wrap; the line breaks fold into single spaces. */
static char *join_folded(const char *first, char **continuation, size_t count) {
    StrBuf value;
    sb_init(&value);
    sb_append(&value, first);
    for (size_t i = 0; i < count; i++) {
        if (!is_blank(continuation[i])) {
            if (value.length > 0) sb_append_char(&value, ' ');
            char *stripped = jstrip(continuation[i]);
            sb_append(&value, stripped);
            free(stripped);
        }
    }
    return sb_finish(&value);
}

/* "|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed. */
static char *block_scalar(bool literal, char **lines, size_t count) {
    size_t indent = (size_t)-1;
    for (size_t i = 0; i < count; i++) {
        if (!is_blank(lines[i])) {
            size_t leading = leading_whitespace_count(lines[i]);
            if (leading < indent) indent = leading;
        }
    }
    StrBuf value;
    sb_init(&value);
    for (size_t i = 0; i < count; i++) {
        const char *content = is_blank(lines[i]) ? "" : skip_code_points(lines[i], indent);
        if (value.length > 0) {
            sb_append_char(&value, literal || *content == '\0' ? '\n' : ' ');
        }
        sb_append(&value, content);
    }
    char *joined = sb_finish(&value);
    char *stripped = jstrip(joined);
    free(joined);
    return stripped;
}

static char *double_quoted(const char *raw) {
    StrBuf value;
    sb_init(&value);
    size_t length = strlen(raw);
    for (size_t i = 1; i < length; i++) {
        char c = raw[i];
        if (c == '"') break;
        if (c == '\\' && i + 1 < length) {
            char escaped = raw[++i];
            switch (escaped) {
                case 'n': sb_append_char(&value, '\n'); break;
                case 't': sb_append_char(&value, '\t'); break;
                /* "\0" stands for NUL, which a C string can't hold; it ends the value instead. */
                case '0': return sb_finish(&value);
                default: sb_append_char(&value, escaped); break; /* \" \\ \/ and anything else stand for themselves */
            }
        } else {
            sb_append_char(&value, c);
        }
    }
    return sb_finish(&value);
}

static char *single_quoted(const char *raw) {
    StrBuf value;
    sb_init(&value);
    size_t length = strlen(raw);
    for (size_t i = 1; i < length; i++) {
        char c = raw[i];
        if (c == '\'') {
            if (i + 1 < length && raw[i + 1] == '\'') {
                sb_append_char(&value, '\''); /* '' is an escaped quote */
                i++;
                continue;
            }
            break;
        }
        sb_append_char(&value, c);
    }
    return sb_finish(&value);
}

/* In a plain value, " #" starts a comment. */
static char *strip_comment(const char *value) {
    const char *hash = strstr(value, " #");
    return hash ? jstrip_n(value, (size_t)(hash - value)) : jstrip(value);
}

static void parse_yaml(Frontmatter *frontmatter, char **lines, size_t count) {
    size_t capacity = 0;
    size_t i = 0;
    while (i < count) {
        const char *line = lines[i];
        if (is_blank(line) || *skip_leading_whitespace(line) == '#' || starts_with_whitespace(line)) {
            i++; /* blank, a comment, or stray indentation that belongs to nothing */
            continue;
        }
        const char *colon = strchr(line, ':');
        if (!colon || colon == line) {
            i++;
            continue;
        }
        char *key = jstrip_n(line, (size_t)(colon - line));
        char *value = jstrip(colon + 1);
        i++;

        /* Gather the indented lines that continue this key. */
        size_t start = i;
        while (i < count && (is_blank(lines[i]) || starts_with_whitespace(lines[i]))) i++;
        char **continuation = lines + start;
        size_t continuation_count = i - start;

        char *parsed;
        if (value[0] == '|' || value[0] == '>') {
            parsed = block_scalar(value[0] == '|', continuation, continuation_count);
        } else {
            char *joined = join_folded(value, continuation, continuation_count);
            if (value[0] == '"') {
                parsed = double_quoted(joined);
            } else if (value[0] == '\'') {
                parsed = single_quoted(joined);
            } else {
                parsed = strip_comment(joined);
            }
            free(joined);
        }
        free(value);
        put(frontmatter, &capacity, key, parsed);
    }
}

static char *join_lines(char **lines, size_t count) {
    StrBuf joined;
    sb_init(&joined);
    for (size_t i = 0; i < count; i++) {
        if (i > 0) sb_append_char(&joined, '\n');
        sb_append(&joined, lines[i]);
    }
    return sb_finish(&joined);
}

/* text.replace("\r\n", "\n"), without a leading byte order mark. */
static char *normalize(const char *text) {
    if (starts_with(text, "\xEF\xBB\xBF")) text += 3;
    StrBuf out;
    sb_init(&out);
    for (const char *p = text; *p; p++) {
        if (p[0] == '\r' && p[1] == '\n') continue;
        sb_append_char(&out, *p);
    }
    return sb_finish(&out);
}

Frontmatter frontmatter_parse(const char *text) {
    Frontmatter frontmatter = {NULL, 0, NULL};
    char *normalized = normalize(text);
    Lines lines = split_lines(normalized);

    size_t end = 0;
    bool found = false;
    if (lines.count > 0 && is_fence(lines.items[0])) {
        for (size_t i = 1; i < lines.count; i++) {
            if (is_fence(lines.items[i])) {
                end = i;
                found = true;
                break;
            }
        }
    }
    if (!found) {
        frontmatter.body = jstrip(normalized); /* no frontmatter: it's all body */
    } else {
        char *body = join_lines(lines.items + end + 1, lines.count - end - 1);
        frontmatter.body = jstrip(body);
        free(body);
        parse_yaml(&frontmatter, lines.items + 1, end - 1);
    }
    free_lines(&lines);
    free(normalized);
    return frontmatter;
}

const char *frontmatter_get(const Frontmatter *frontmatter, const char *key) {
    for (size_t i = 0; i < frontmatter->field_count; i++) {
        if (strcmp(frontmatter->fields[i].key, key) == 0) return frontmatter->fields[i].value;
    }
    return NULL;
}

void frontmatter_free(Frontmatter *frontmatter) {
    for (size_t i = 0; i < frontmatter->field_count; i++) {
        free(frontmatter->fields[i].key);
        free(frontmatter->fields[i].value);
    }
    free(frontmatter->fields);
    free(frontmatter->body);
    frontmatter->fields = NULL;
    frontmatter->field_count = 0;
    frontmatter->body = NULL;
}
