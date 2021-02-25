#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "commands.h"

#define ID_PART_MAX ((uint64_t)INT64_MAX)

static const StreamId ID_ZERO = {0, 0};

static int compare_ids(StreamId a, StreamId b) {
    if (a.ms != b.ms) {
        return a.ms < b.ms ? -1 : 1;
    }
    if (a.seq != b.seq) {
        return a.seq < b.seq ? -1 : 1;
    }
    return 0;
}

static const char *const INVALID_ID = "ERR Invalid stream ID specified as stream command argument";

/* A non-negative 64-bit number, as one half of an ID. */
static bool parse_part(const char *p, size_t len, uint64_t *out) {
    long long value;
    if (!parse_ll(p, len, &value) || value < 0) {
        return false;
    }
    *out = (uint64_t)value;
    return true;
}

static void bulk_id(Buf *out, StreamId id) {
    char text[48];
    int n = snprintf(text, sizeof text, "%" PRIu64 "-%" PRIu64, id.ms, id.seq);
    resp_bulk(out, text, (size_t)n);
}

/* Handles the three ways to give an ID: 5-3, 5-* and *. NULL on success, else the error. */
static const char *next_id(const Str *requested, StreamId last, StreamId *out) {
    StreamId id;
    if (str_eq(requested, "*")) {
        uint64_t now = (uint64_t)now_ms();
        id.ms = now > last.ms ? now : last.ms;
        id.seq = id.ms == last.ms ? last.seq + 1 : 0;
    } else {
        const char *dash = memchr(requested->p, '-', requested->len);
        size_t ms_len = dash != NULL ? (size_t)(dash - requested->p) : requested->len;
        if (!parse_part(requested->p, ms_len, &id.ms)) {
            return INVALID_ID;
        }
        const char *seq = dash != NULL ? dash + 1 : "0";
        size_t seq_len = dash != NULL ? requested->len - ms_len - 1 : 1;
        if (seq_len == 1 && seq[0] == '*') {
            // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
            id.seq = id.ms == last.ms ? last.seq + 1 : (id.ms == 0 ? 1 : 0);
        } else if (!parse_part(seq, seq_len, &id.seq)) {
            return INVALID_ID;
        }
    }

    if (compare_ids(id, ID_ZERO) == 0) {
        return "ERR The ID specified in XADD must be greater than 0-0";
    }
    if (compare_ids(id, last) <= 0) {
        return "ERR The ID specified in XADD is equal or smaller than the target stream top item";
    }
    *out = id;
    return NULL;
}

Status cmd_xadd(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 5 || (cmd->argc - 3) % 2 != 0) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    LOOKUP(v, key, VT_STREAM);
    // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    StreamId id;
    const char *error = next_id(&cmd->argv[2], v == NULL ? ID_ZERO : v->stream.last, &id);
    if (error != NULL) {
        resp_error(out, error);
        return ST_OK;
    }
    if (v == NULL) {
        v = db_put(key, VT_STREAM);
    }
    Stream *s = &v->stream;
    if (s->len == s->cap) {
        s->cap = s->cap ? s->cap * 2 : 8;
        s->entries = xrealloc(s->entries, s->cap * sizeof(StreamEntry));
    }
    StreamEntry *e = &s->entries[s->len++];
    e->id = id;
    e->nfields = cmd->argc - 3;
    e->fields = xmalloc((size_t)e->nfields * sizeof(Str));
    for (int i = 0; i < e->nfields; i++) {
        e->fields[i] = str_dup(cmd->argv[3 + i].p, cmd->argv[3 + i].len);
    }
    s->last = id;
    db_touch(key);
    bulk_id(out, id);
    return ST_OK;
}

/* Range ends: - and + for the very start and end, and a bare time means all of its sequences. */
static bool parse_bound(const Str *text, bool is_end, StreamId *out) {
    if (str_eq(text, "-")) {
        *out = ID_ZERO;
        return true;
    }
    if (str_eq(text, "+")) {
        out->ms = ID_PART_MAX;
        out->seq = ID_PART_MAX;
        return true;
    }
    const char *dash = memchr(text->p, '-', text->len);
    if (dash == NULL) {
        out->seq = is_end ? ID_PART_MAX : 0;
        return parse_part(text->p, text->len, &out->ms);
    }
    size_t ms_len = (size_t)(dash - text->p);
    return parse_part(text->p, ms_len, &out->ms) && parse_part(dash + 1, text->len - ms_len - 1, &out->seq);
}

static void encode_entry(Buf *out, const StreamEntry *e) {
    resp_array(out, 2);
    bulk_id(out, e->id);
    resp_array(out, e->nfields);
    for (int i = 0; i < e->nfields; i++) {
        resp_bulk_str(out, &e->fields[i]);
    }
}

Status cmd_xrange(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_STREAM);
    StreamId start, end;
    if (!parse_bound(&cmd->argv[2], false, &start) || !parse_bound(&cmd->argv[3], true, &end)) {
        resp_error(out, INVALID_ID);
        return ST_OK;
    }
    if (v == NULL) {
        resp_array(out, 0);
        return ST_OK;
    }
    long long matches = 0;
    for (size_t i = 0; i < v->stream.len; i++) {
        StreamId id = v->stream.entries[i].id;
        if (compare_ids(id, start) >= 0 && compare_ids(id, end) <= 0) {
            matches++;
        }
    }
    resp_array(out, matches);
    for (size_t i = 0; i < v->stream.len; i++) {
        StreamId id = v->stream.entries[i].id;
        if (compare_ids(id, start) >= 0 && compare_ids(id, end) <= 0) {
            encode_entry(out, &v->stream.entries[i]);
        }
    }
    return ST_OK;
}

/* Appends [key, entries] groups for each stream with something newer than its ID. Returns how many. */
static Status new_entries(const Str *keys, const StreamId *after, int count, Buf *groups, long long *ngroups) {
    *ngroups = 0;
    for (int i = 0; i < count; i++) {
        LOOKUP(v, &keys[i], VT_STREAM);
        if (v == NULL) {
            continue;
        }
        long long fresh = 0;
        for (size_t j = 0; j < v->stream.len; j++) {
            if (compare_ids(v->stream.entries[j].id, after[i]) > 0) {
                fresh++;
            }
        }
        if (fresh == 0) {
            continue;
        }
        resp_array(groups, 2);
        resp_bulk_str(groups, &keys[i]);
        resp_array(groups, fresh);
        for (size_t j = 0; j < v->stream.len; j++) {
            if (compare_ids(v->stream.entries[j].id, after[i]) > 0) {
                encode_entry(groups, &v->stream.entries[j]);
            }
        }
        (*ngroups)++;
    }
    return ST_OK;
}

/* XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ... */
Status cmd_xread(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    bool block = false;
    long long block_millis = 0;
    int streams_at = -1;
    for (int i = 1; i < cmd->argc && streams_at < 0; i++) {
        const Str *word = &cmd->argv[i];
        if (str_eq_nocase(word, "BLOCK")) {
            if (++i >= cmd->argc) {
                return ST_ARGS;
            }
            if (!parse_ll(cmd->argv[i].p, cmd->argv[i].len, &block_millis)) {
                return ST_NOT_INT;
            }
            block = true;
        } else if (str_eq_nocase(word, "COUNT")) {
            i++; // accepted, but we always return everything
        } else if (str_eq_nocase(word, "STREAMS")) {
            streams_at = i;
        } else {
            resp_error(out, "ERR syntax error");
            return ST_OK;
        }
    }
    int remaining = cmd->argc - streams_at - 1;
    if (streams_at < 0 || remaining == 0 || remaining % 2 != 0) {
        resp_error(out, "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.");
        return ST_OK;
    }

    int count = remaining / 2;
    const Str *keys = &cmd->argv[streams_at + 1];
    StreamId *after = xmalloc((size_t)count * sizeof(StreamId));
    for (int i = 0; i < count; i++) {
        const Str *id = &cmd->argv[streams_at + 1 + count + i];
        if (str_eq(id, "$")) {
            // $ means "only what arrives from now on", so pin it to today's last ID.
            bool wrong_type;
            Value *v = db_get_typed(&keys[i], VT_STREAM, &wrong_type);
            if (wrong_type) {
                free(after);
                return ST_WRONGTYPE;
            }
            after[i] = v == NULL ? ID_ZERO : v->stream.last;
        } else if (!parse_bound(id, false, &after[i])) {
            free(after);
            resp_error(out, INVALID_ID);
            return ST_OK;
        }
    }

    int64_t deadline = -1; // forever
    if (block && block_millis != 0) {
        deadline = now_ms() + block_millis;
    }
    Status status = ST_OK;
    Buf groups = {0};
    for (;;) {
        long long ngroups;
        groups.len = 0;
        status = new_entries(keys, after, count, &groups, &ngroups);
        if (status != ST_OK) {
            break;
        }
        if (ngroups > 0) {
            resp_array(out, ngroups);
            buf_append(out, groups.data, groups.len);
            break;
        }
        if (!block || (deadline >= 0 && deadline - now_ms() <= 0)) {
            resp_null_array(out);
            break;
        }
        db_wait(deadline);
    }
    buf_free(&groups);
    free(after);
    return status;
}
