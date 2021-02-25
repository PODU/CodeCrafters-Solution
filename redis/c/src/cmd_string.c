/* Plain string keys, plus the commands that work on any key. */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "commands.h"

Status cmd_set(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    bool has_expiry = false;
    int64_t deadline = 0;
    for (int i = 3; i < cmd->argc; i++) {
        bool ex = str_eq_nocase(&cmd->argv[i], "EX");
        if (!ex && !str_eq_nocase(&cmd->argv[i], "PX")) {
            resp_error(out, "ERR syntax error");
            return ST_OK;
        }
        if (++i >= cmd->argc) {
            return ST_ARGS;
        }
        long long amount;
        if (!parse_ll(cmd->argv[i].p, cmd->argv[i].len, &amount)) {
            return ST_NOT_INT;
        }
        has_expiry = true;
        // Wraps on absurd values like Java does, rather than overflowing.
        deadline = (int64_t)((uint64_t)now_ms() + (ex ? (uint64_t)amount * 1000u : (uint64_t)amount));
    }
    const Str *key = &cmd->argv[1];
    db_put_string(key, str_dup(cmd->argv[2].p, cmd->argv[2].len));
    db_set_expiry(key, has_expiry, deadline);
    resp_simple(out, "OK");
    return ST_OK;
}

Status cmd_get(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_STRING);
    if (v == NULL) {
        resp_null_bulk(out);
    } else {
        resp_bulk_str(out, &v->str);
    }
    return ST_OK;
}

Status cmd_del(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    long long removed = 0;
    for (int i = 1; i < cmd->argc; i++) {
        if (db_remove(&cmd->argv[i])) {
            removed++;
        }
    }
    resp_int(out, removed);
    return ST_OK;
}

Status cmd_incr(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    LOOKUP(v, key, VT_STRING);
    long long current = 0;
    if (v != NULL && !parse_ll(v->str.p, v->str.len, &current)) {
        return ST_NOT_INT;
    }
    if (current == LLONG_MAX) {
        return ST_NOT_INT;
    }
    long long value = current + 1;
    char text[32];
    int n = snprintf(text, sizeof text, "%lld", value);
    db_put_string(key, str_dup(text, (size_t)n));
    resp_int(out, value);
    return ST_OK;
}

Status cmd_type(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    resp_simple(out, db_type_name(&cmd->argv[1]));
    return ST_OK;
}

/* Is c in a [...] set? Ranges like a-z work, and everything else is literal. */
static bool in_set(const char *set, size_t len, unsigned char c) {
    for (size_t i = 0; i < len; i++) {
        unsigned char from = (unsigned char)set[i];
        if (i + 2 < len && set[i + 1] == '-') {
            unsigned char to = (unsigned char)set[i + 2];
            if (c >= from && c <= to) {
                return true;
            }
            i += 2;
        } else if (c == from) {
            return true;
        }
    }
    return false;
}

/* Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape. */
static bool glob_match(const char *p, size_t plen, const char *s, size_t slen) {
    size_t pi = 0;
    size_t si = 0;
    while (pi < plen) {
        char pc = p[pi];
        if (pc == '*') {
            while (pi < plen && p[pi] == '*') {
                pi++;
            }
            if (pi == plen) {
                return true;
            }
            for (size_t k = si; k <= slen; k++) {
                if (glob_match(p + pi, plen - pi, s + k, slen - k)) {
                    return true;
                }
            }
            return false;
        }
        if (pc == '?') {
            if (si >= slen) {
                return false;
            }
            si++;
            pi++;
            continue;
        }
        if (pc == '[') {
            const char *close = pi + 1 < plen ? memchr(p + pi + 1, ']', plen - pi - 1) : NULL;
            if (close != NULL) {
                size_t set_start = pi + 1;
                size_t set_len = (size_t)(close - p) - set_start;
                if (si >= slen || !in_set(p + set_start, set_len, (unsigned char)s[si])) {
                    return false;
                }
                si++;
                pi = (size_t)(close - p) + 1;
                continue;
            }
            // An unclosed [ is just a character.
        }
        if (pc == '\\') {
            if (pi + 1 >= plen) {
                pi++; // a lone trailing backslash means nothing
                continue;
            }
            pi++;
            pc = p[pi];
        }
        if (si >= slen || s[si] != pc) {
            return false;
        }
        si++;
        pi++;
    }
    return si == slen;
}

Status cmd_keys(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    const Str *pattern = &cmd->argv[1];
    size_t count;
    KeyRef *keys = db_live_keys(&count);
    size_t matched = 0;
    for (size_t i = 0; i < count; i++) {
        if (glob_match(pattern->p, pattern->len, keys[i].key, keys[i].len)) {
            keys[matched++] = keys[i];
        }
    }
    resp_array(out, (long long)matched);
    for (size_t i = 0; i < matched; i++) {
        resp_bulk(out, keys[i].key, keys[i].len);
    }
    free(keys);
    return ST_OK;
}
