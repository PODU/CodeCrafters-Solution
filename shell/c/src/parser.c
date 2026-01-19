/*
 * Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and >
 * operators, in one pass. Expansion happens here because word splitting depends on the
 * quotes around a value.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <stdlib.h>
#include <string.h>

#include "shell.h"

typedef struct {
    Shell *sh;
    const char *input;
    size_t len;
    size_t pos;
    Str word;
    bool in_word;
    bool plain; /* the current word has no quotes, escapes or expansions */
    ParsedLine *out;
    Command current;
    bool has_content;
    bool expecting_target;
    int target_fd;
    bool target_append;
    const char *error; /* the token of the first syntax error */
} Parser;

static bool is_name_char(char c) { return c == '_' || isalnum((unsigned char)c); }

bool is_valid_name(const char *name) {
    if (!*name || !(name[0] == '_' || isalpha((unsigned char)name[0]))) return false;
    for (const char *p = name; *p; p++) {
        if (!is_name_char(*p)) return false;
    }
    return true;
}

static void start_word(Parser *p) {
    if (!p->in_word) {
        p->in_word = true;
        p->plain = true;
    }
    p->has_content = true;
}

static void start_quoted_word(Parser *p) {
    start_word(p);
    p->plain = false;
}

static void end_word(Parser *p) {
    if (!p->in_word) return;
    char *word = str_take(&p->word);
    if (p->expecting_target) {
        Command *c = &p->current;
        c->redirections = xrealloc(c->redirections, (c->redirection_count + 1) * sizeof *c->redirections);
        c->redirections[c->redirection_count++] = (Redirection){p->target_fd, word, p->target_append};
        p->expecting_target = false;
    } else {
        strvec_push(&p->current.argv, word);
    }
    p->in_word = false;
}

static void end_command(Parser *p) {
    ParsedLine *out = p->out;
    out->commands = xrealloc(out->commands, (out->count + 1) * sizeof *out->commands);
    out->commands[out->count++] = p->current;
    memset(&p->current, 0, sizeof p->current);
    p->has_content = false;
}

static void fail(Parser *p, const char *token) {
    if (!p->error) p->error = token;
    p->pos = p->len; /* stop scanning */
}

/* $NAME and ${NAME}. Anything else starting with $ is just a dollar sign. */
static void expansion(Parser *p, bool quoted) {
    size_t start, end, next;
    bool valid;
    if (p->pos + 1 < p->len && p->input[p->pos + 1] == '{') {
        start = p->pos + 2;
        const char *close = memchr(p->input + start, '}', p->len - start);
        valid = close != NULL;
        end = valid ? (size_t)(close - p->input) : start;
        next = end + 1;
    } else {
        start = end = p->pos + 1;
        while (end < p->len && is_name_char(p->input[end])) end++;
        next = end;
        valid = true;
    }
    char *name = xstrndup(p->input + start, end - start);
    if (!valid || !is_valid_name(name)) {
        free(name);
        if (!quoted) start_word(p);
        str_push(&p->word, '$');
        p->pos++;
        return;
    }

    const char *value = shell_variable(p->sh, name);
    free(name);
    p->pos = next;
    p->plain = false;
    p->has_content = true;
    if (!value) return; /* an unset name adds nothing, not even an empty word */
    if (quoted) {
        str_append(&p->word, value);
        return;
    }
    for (const char *c = value; *c; c++) { /* unquoted values are split into words */
        if (isspace((unsigned char)*c)) {
            end_word(p);
        } else {
            start_word(p);
            str_push(&p->word, *c);
        }
    }
    p->plain = false;
}

static void scan(Parser *p) {
    while (p->pos < p->len) {
        char c = p->input[p->pos];
        switch (c) {
        case '\'': {
            start_quoted_word(p);
            const char *close = memchr(p->input + p->pos + 1, '\'', p->len - p->pos - 1);
            size_t end = close ? (size_t)(close - p->input) : p->len;
            str_append_n(&p->word, p->input + p->pos + 1, end - p->pos - 1);
            p->pos = end + 1;
            break;
        }
        case '"':
            start_quoted_word(p);
            p->pos++;
            while (p->pos < p->len && p->input[p->pos] != '"') {
                char d = p->input[p->pos];
                if (d == '\\' && p->pos + 1 < p->len && strchr("\"\\$`\n", p->input[p->pos + 1])) {
                    str_push(&p->word, p->input[p->pos + 1]);
                    p->pos += 2;
                } else if (d == '$') {
                    expansion(p, true);
                } else {
                    str_push(&p->word, d);
                    p->pos++;
                }
            }
            p->pos++;
            break;
        case '\\':
            start_quoted_word(p);
            if (p->pos + 1 < p->len) str_push(&p->word, p->input[p->pos + 1]);
            p->pos += 2;
            break;
        case '$':
            expansion(p, false);
            break;
        case '|':
            end_word(p);
            if (p->expecting_target || !p->has_content) { fail(p, "|"); return; }
            end_command(p);
            p->pos++;
            break;
        case '&': {
            end_word(p);
            /* There's no && or mid-line &, so the only legal place is the very end. */
            bool rest_blank = true;
            for (size_t i = p->pos + 1; i < p->len; i++) {
                if (!isspace((unsigned char)p->input[i])) rest_blank = false;
            }
            if (p->expecting_target || !p->has_content || !rest_blank) { fail(p, "&"); return; }
            p->out->background = true;
            p->pos = p->len;
            break;
        }
        case '>': {
            int fd = 1;
            /* The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
               `cmd "2"> file` and `cmd a2> file` stay as normal arguments. */
            if (p->in_word && p->plain && (strcmp(p->word.data, "1") == 0 || strcmp(p->word.data, "2") == 0)) {
                fd = p->word.data[0] - '0';
                str_clear(&p->word);
                p->in_word = false;
            }
            end_word(p);
            if (p->expecting_target) { fail(p, ">"); return; }
            bool append = p->pos + 1 < p->len && p->input[p->pos + 1] == '>';
            p->pos += append ? 2 : 1;
            p->expecting_target = true;
            p->target_fd = fd;
            p->target_append = append;
            p->has_content = true;
            break;
        }
        case '~': {
            char next = p->pos + 1 < p->len ? p->input[p->pos + 1] : '\0';
            bool stands_alone = next == '\0' || next == '/' || isspace((unsigned char)next);
            const char *home = shell_variable(p->sh, "HOME");
            if (!p->in_word && stands_alone && home) {
                start_quoted_word(p);
                str_append(&p->word, home);
            } else {
                start_word(p);
                str_push(&p->word, '~');
            }
            p->pos++;
            break;
        }
        default:
            if (isspace((unsigned char)c)) {
                end_word(p);
            } else {
                start_word(p);
                str_push(&p->word, c);
            }
            p->pos++;
        }
    }
}

bool parse_line(Shell *sh, const char *line, ParsedLine *out, const char **error_token) {
    memset(out, 0, sizeof *out);
    Parser p = {.sh = sh, .input = line, .len = strlen(line), .out = out};
    str_init(&p.word);
    scan(&p);
    if (!p.error) {
        end_word(&p);
        if (p.expecting_target) {
            p.error = "newline";
        } else if (p.has_content) {
            end_command(&p);
        } else if (out->count > 0) {
            p.error = "newline"; /* the line ended right after a | */
        }
    }
    str_free(&p.word);
    if (p.error) {
        /* Whatever was half built goes too. */
        out->commands = xrealloc(out->commands, (out->count + 1) * sizeof *out->commands);
        out->commands[out->count++] = p.current;
        free_parsed_line(out);
        *error_token = p.error;
        return false;
    }
    strvec_free(&p.current.argv);
    free(p.current.redirections);
    return true;
}

void free_parsed_line(ParsedLine *parsed) {
    for (size_t i = 0; i < parsed->count; i++) {
        Command *c = &parsed->commands[i];
        strvec_free(&c->argv);
        for (size_t r = 0; r < c->redirection_count; r++) free(c->redirections[r].target);
        free(c->redirections);
    }
    free(parsed->commands);
    memset(parsed, 0, sizeof *parsed);
}
