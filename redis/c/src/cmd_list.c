#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "commands.h"

/*
 * Clients blocked in BLPOP, per key, in the order they started waiting.
 * Whoever has waited longest gets the next element. Each blocked call is
 * identified by a ticket: the address of a local variable in its stack frame.
 */
typedef struct {
    const void **tickets;
    size_t len, cap;
} WaitQueue;

static Dict waiting; /* key -> WaitQueue* */
static bool waiting_ready = false;

static WaitQueue *queue_for(const Str *key, bool create) {
    if (!waiting_ready) {
        dict_init(&waiting);
        waiting_ready = true;
    }
    if (!create) {
        DictEntry *e = dict_find(&waiting, key->p, key->len);
        return e == NULL ? NULL : e->val;
    }
    DictEntry *e = dict_add(&waiting, key->p, key->len, NULL);
    if (e->val == NULL) {
        e->val = xcalloc(1, sizeof(WaitQueue));
    }
    return e->val;
}

static void enqueue(const Str *key, const void *ticket) {
    WaitQueue *q = queue_for(key, true);
    if (q->len == q->cap) {
        q->cap = q->cap ? q->cap * 2 : 4;
        q->tickets = xrealloc(q->tickets, q->cap * sizeof(void *));
    }
    q->tickets[q->len++] = ticket;
}

static void dequeue(const Str *key, const void *ticket) {
    WaitQueue *q = queue_for(key, false);
    if (q == NULL) {
        return;
    }
    for (size_t i = 0; i < q->len; i++) {
        if (q->tickets[i] == ticket) {
            memmove(&q->tickets[i], &q->tickets[i + 1], (q->len - i - 1) * sizeof(void *));
            q->len--;
            break;
        }
    }
    if (q->len == 0) {
        free(q->tickets);
        free(q);
        dict_remove(&waiting, key->p, key->len);
    }
}

static Status push(Cmd *cmd, Buf *out, bool at_front) {
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    LOOKUP(v, key, VT_LIST);
    if (v == NULL) {
        v = db_put(key, VT_LIST);
    }
    for (int i = 2; i < cmd->argc; i++) {
        Str item = str_dup(cmd->argv[i].p, cmd->argv[i].len);
        if (at_front) {
            list_push_front(&v->list, item); // so LPUSH a b c gives c b a, like Redis
        } else {
            list_push_back(&v->list, item);
        }
    }
    long long length = (long long)v->list.len;
    db_touch(key);
    resp_int(out, length);
    return ST_OK;
}

Status cmd_rpush(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    return push(cmd, out, false);
}

Status cmd_lpush(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    return push(cmd, out, true);
}

Status cmd_lrange(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_LIST);
    if (v == NULL) {
        resp_array(out, 0);
        return ST_OK;
    }
    long long start, stop, from, to;
    if (!parse_ll(cmd->argv[2].p, cmd->argv[2].len, &start) || !parse_ll(cmd->argv[3].p, cmd->argv[3].len, &stop)) {
        return ST_NOT_INT;
    }
    if (!resolve_range(start, stop, (long long)v->list.len, &from, &to)) {
        resp_array(out, 0);
        return ST_OK;
    }
    resp_array(out, to - from + 1);
    for (long long i = from; i <= to; i++) {
        resp_bulk_str(out, list_at(&v->list, (size_t)i));
    }
    return ST_OK;
}

Status cmd_llen(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_LIST);
    resp_int(out, v == NULL ? 0 : (long long)v->list.len);
    return ST_OK;
}

/* Pops up to count items into a reply array (or a single bulk when as_array is false). */
static void pop_into(const Str *key, Value *v, size_t count, bool as_array, Buf *out) {
    if (count > v->list.len) {
        count = v->list.len;
    }
    if (as_array) {
        resp_array(out, (long long)count);
    }
    for (size_t i = 0; i < count; i++) {
        Str item = list_pop_front(&v->list);
        resp_bulk_str(out, &item);
        str_free(&item);
    }
    if (v->list.len == 0) {
        db_remove(key); // Redis never keeps an empty list around
    } else {
        db_touch(key);
    }
}

Status cmd_lpop(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    LOOKUP(v, key, VT_LIST);
    if (cmd->argc < 3) {
        if (v == NULL) {
            resp_null_bulk(out);
        } else {
            pop_into(key, v, 1, false, out);
        }
        return ST_OK;
    }
    int count;
    if (!parse_int(cmd->argv[2].p, cmd->argv[2].len, &count)) {
        return ST_NOT_INT;
    }
    if (count < 0) {
        resp_error(out, "ERR value is out of range, must be positive");
        return ST_OK;
    }
    if (v == NULL) {
        resp_null_array(out);
    } else {
        pop_into(key, v, (size_t)count, true, out);
    }
    return ST_OK;
}

Status cmd_blpop(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    const Str *keys = &cmd->argv[1];
    int nkeys = cmd->argc - 2;
    const Str *timeout = &cmd->argv[cmd->argc - 1];
    double seconds;
    if (!parse_double(timeout->p, timeout->len, &seconds)) {
        resp_error(out, "ERR timeout is not a float or out of range");
        return ST_OK;
    }
    if (seconds < 0) {
        resp_error(out, "ERR timeout is negative");
        return ST_OK;
    }

    int ticket_storage;
    const void *ticket = &ticket_storage;
    for (int i = 0; i < nkeys; i++) {
        enqueue(&keys[i], ticket);
    }
    int64_t deadline = -1; // forever
    if (seconds > 0 && !isnan(seconds)) {
        double millis = ceil(seconds * 1000);
        if (millis < 9e15) {
            deadline = now_ms() + (int64_t)millis;
        }
    } else if (isnan(seconds)) {
        deadline = now_ms();
    }

    Status status = ST_OK;
    bool done = false;
    while (!done) {
        for (int i = 0; i < nkeys && !done; i++) {
            bool wrong_type;
            Value *v = db_get_typed(&keys[i], VT_LIST, &wrong_type);
            if (wrong_type) {
                status = ST_WRONGTYPE;
                done = true;
                break;
            }
            WaitQueue *q = queue_for(&keys[i], false);
            if (v != NULL && q != NULL && q->len > 0 && q->tickets[0] == ticket) {
                Str value = list_pop_front(&v->list);
                if (v->list.len == 0) {
                    db_remove(&keys[i]);
                } else {
                    db_touch(&keys[i]);
                }
                // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                Str lpop[2] = {{"LPOP", 4}, keys[i]};
                record_write(2, lpop);
                resp_array(out, 2);
                resp_bulk_str(out, &keys[i]);
                resp_bulk_str(out, &value);
                str_free(&value);
                done = true;
            }
        }
        if (done) {
            break;
        }
        if (deadline >= 0 && deadline - now_ms() <= 0) {
            resp_null_array(out);
            break;
        }
        db_wait(deadline);
    }

    for (int i = 0; i < nkeys; i++) {
        dequeue(&keys[i], ticket);
    }
    db_notify(); // the next client in line may be able to go now
    return status;
}
