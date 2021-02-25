#include <math.h>
#include <stdlib.h>
#include <strings.h>

#include "commands.h"

static bool parse_score(const Str *text, double *score) {
    if (str_eq_nocase(text, "inf") || str_eq_nocase(text, "+inf")) {
        *score = INFINITY;
        return true;
    }
    if (str_eq_nocase(text, "-inf")) {
        *score = -INFINITY;
        return true;
    }
    return parse_double(text->p, text->len, score) && !isnan(*score);
}

Status cmd_zadd(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4 || (cmd->argc - 2) % 2 != 0) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    int pairs = (cmd->argc - 2) / 2;

    // Parse every score first so a bad one leaves the set untouched.
    double *scores = xmalloc((size_t)pairs * sizeof(double));
    for (int i = 0; i < pairs; i++) {
        if (!parse_score(&cmd->argv[2 + i * 2], &scores[i])) {
            free(scores);
            resp_error(out, "ERR value is not a valid float");
            return ST_OK;
        }
    }

    bool wrong_type;
    Value *v = db_get_typed(key, VT_ZSET, &wrong_type);
    if (wrong_type) {
        free(scores);
        return ST_WRONGTYPE;
    }
    if (v == NULL) {
        v = db_put(key, VT_ZSET);
    }
    long long added = 0;
    for (int i = 0; i < pairs; i++) {
        const Str *member = &cmd->argv[3 + i * 2];
        if (zset_add(&v->zset, member->p, member->len, scores[i])) {
            added++;
        }
    }
    free(scores);
    db_touch(key);
    resp_int(out, added);
    return ST_OK;
}

Status cmd_zrank(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    long rank = v == NULL ? -1 : zset_rank(&v->zset, cmd->argv[2].p, cmd->argv[2].len);
    if (rank < 0) {
        resp_null_bulk(out);
    } else {
        resp_int(out, rank);
    }
    return ST_OK;
}

Status cmd_zrange(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    if (v == NULL) {
        resp_array(out, 0);
        return ST_OK;
    }
    long long start, stop, from, to;
    if (!parse_ll(cmd->argv[2].p, cmd->argv[2].len, &start) || !parse_ll(cmd->argv[3].p, cmd->argv[3].len, &stop)) {
        return ST_NOT_INT;
    }
    if (!resolve_range(start, stop, (long long)v->zset.len, &from, &to)) {
        resp_array(out, 0);
        return ST_OK;
    }
    resp_array(out, to - from + 1);
    for (long long i = from; i <= to; i++) {
        resp_bulk(out, v->zset.order[i].name, v->zset.order[i].len);
    }
    return ST_OK;
}

Status cmd_zcard(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    resp_int(out, v == NULL ? 0 : (long long)v->zset.len);
    return ST_OK;
}

Status cmd_zscore(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    double score;
    if (v == NULL || !zset_score(&v->zset, cmd->argv[2].p, cmd->argv[2].len, &score)) {
        resp_null_bulk(out);
        return ST_OK;
    }
    char text[400];
    size_t n = format_number(score, text);
    resp_bulk(out, text, n);
    return ST_OK;
}

Status cmd_zrem(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    LOOKUP(v, key, VT_ZSET);
    if (v == NULL) {
        resp_int(out, 0);
        return ST_OK;
    }
    long long removed = 0;
    for (int i = 2; i < cmd->argc; i++) {
        if (zset_remove(&v->zset, cmd->argv[i].p, cmd->argv[i].len)) {
            removed++;
        }
    }
    if (v->zset.len == 0) {
        db_remove(key);
    } else if (removed > 0) {
        db_touch(key);
    }
    resp_int(out, removed);
    return ST_OK;
}
