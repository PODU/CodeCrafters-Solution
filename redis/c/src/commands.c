#include "commands.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "config.h"

/* Routes each command to its handler, after the checks that apply to all of them. */

typedef struct {
    const char *name;
    Handler handler;
    bool write; /* copied to replicas and the AOF when it succeeds */
} CommandDef;

static const CommandDef COMMANDS[] = {
    {"PING", cmd_ping, false},
    {"ECHO", cmd_echo, false},
    {"CONFIG", cmd_config, false},
    {"INFO", cmd_info, false},
    {"COMMAND", cmd_command, false},
    {"SET", cmd_set, true},
    {"GET", cmd_get, false},
    {"DEL", cmd_del, true},
    {"INCR", cmd_incr, true},
    {"TYPE", cmd_type, false},
    {"KEYS", cmd_keys, false},
    {"SETBIT", cmd_setbit, true},
    {"GETBIT", cmd_getbit, false},
    {"STRLEN", cmd_strlen, false},
    {"BITCOUNT", cmd_bitcount, false},
    {"BITOP", cmd_bitop, true},
    {"RPUSH", cmd_rpush, true},
    {"LPUSH", cmd_lpush, true},
    {"LRANGE", cmd_lrange, false},
    {"LLEN", cmd_llen, false},
    {"LPOP", cmd_lpop, true},
    {"BLPOP", cmd_blpop, false}, /* logs a plain LPOP itself when it pops */
    {"XADD", cmd_xadd, true},
    {"XRANGE", cmd_xrange, false},
    {"XREAD", cmd_xread, false},
    {"ZADD", cmd_zadd, true},
    {"ZRANK", cmd_zrank, false},
    {"ZRANGE", cmd_zrange, false},
    {"ZCARD", cmd_zcard, false},
    {"ZSCORE", cmd_zscore, false},
    {"ZREM", cmd_zrem, true},
    {"GEOADD", cmd_geoadd, true},
    {"GEOPOS", cmd_geopos, false},
    {"GEODIST", cmd_geodist, false},
    {"GEOSEARCH", cmd_geosearch, false},
    {"SUBSCRIBE", cmd_subscribe, false},
    {"UNSUBSCRIBE", cmd_unsubscribe, false},
    {"PUBLISH", cmd_publish, false},
    {"ACL", cmd_acl, false},
    {"AUTH", cmd_auth, false},
    {"REPLCONF", cmd_replconf, false},
    {"PSYNC", cmd_psync, false},
    {"WAIT", cmd_wait, false},
};

static const char *const ALLOWED_WHILE_SUBSCRIBED[] = {
    "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET",
};

/* While replaying the AOF, writes must not be appended to it all over again. */
static bool replaying = false;

static const CommandDef *find_command(const Str *name) {
    for (size_t i = 0; i < sizeof COMMANDS / sizeof COMMANDS[0]; i++) {
        if (str_eq_nocase(name, COMMANDS[i].name)) {
            return &COMMANDS[i];
        }
    }
    return NULL;
}

static bool allowed_while_subscribed(const Str *name) {
    for (size_t i = 0; i < sizeof ALLOWED_WHILE_SUBSCRIBED / sizeof ALLOWED_WHILE_SUBSCRIBED[0]; i++) {
        if (str_eq_nocase(name, ALLOWED_WHILE_SUBSCRIBED[i])) {
            return true;
        }
    }
    return false;
}

static void unknown_command(Buf *out, const Str *name) {
    buf_puts(out, "-ERR unknown command '");
    buf_append(out, name->p, name->len);
    buf_puts(out, "'\r\n");
}

void commands_init(void) {
    db_init();
    pubsub_init();
    acl_init();
    repl_init(config_replica_of() != NULL);
}

void record_write(int argc, const Str *argv) {
    if (replaying) {
        return;
    }
    if (aof_enabled()) {
        aof_append(argc, argv);
    }
    repl_propagate(argc, argv);
}

/* Runs a single command, appending its reply. The caller holds g_lock. False when there's no reply. */
static bool execute(Client *c, Cmd *cmd, Buf *out) {
    size_t start = out->len;
    const CommandDef *def = find_command(&cmd->argv[0]);
    if (def == NULL) {
        unknown_command(out, &cmd->argv[0]);
        return true;
    }

    Status status = def->handler(c, cmd, out);
    if (status != ST_OK) {
        out->len = start;
    }
    switch (status) {
    case ST_OK:
        break;
    case ST_NONE:
        return false;
    case ST_ARGS: {
        char lower[32];
        size_t n = strlen(def->name);
        for (size_t i = 0; i <= n; i++) {
            lower[i] = (char)tolower((unsigned char)def->name[i]);
        }
        buf_printf(out, "-ERR wrong number of arguments for '%s' command\r\n", lower);
        return true;
    }
    case ST_NOT_INT:
        resp_error(out, "ERR value is not an integer or out of range");
        return true;
    case ST_WRONGTYPE:
        resp_error(out, "WRONGTYPE Operation against a key holding the wrong kind of value");
        return true;
    }

    if (def->write && out->len > start && out->data[start] != '-') {
        record_write(cmd->argc, cmd->argv);
    }
    return true;
}

static void replay_one(Cmd *cmd) {
    static Client *replayer = NULL;
    if (replayer == NULL) {
        replayer = client_new(-1, true);
    }
    Buf discard = {0};
    pthread_mutex_lock(&g_lock);
    execute(replayer, cmd, &discard);
    pthread_mutex_unlock(&g_lock);
    buf_free(&discard);
}

void commands_restore(void) {
    if (config_append_only()) {
        replaying = true;
        if (aof_open(replay_one) != 0) {
            fprintf(stderr, "couldn't set up the append-only file\n");
        }
        replaying = false;
    } else {
        char path[8192];
        snprintf(path, sizeof path, "%s/%s", config_get("dir"), config_get("dbfilename"));
        pthread_mutex_lock(&g_lock);
        if (rdb_load_file(path) != 0) {
            fprintf(stderr, "couldn't read the RDB file %s\n", path);
        }
        pthread_mutex_unlock(&g_lock);
    }
}

static Status watch(Client *c, Cmd *cmd, Buf *out) {
    if (c->in_multi) {
        resp_error(out, "ERR WATCH inside MULTI is not allowed");
        return ST_OK;
    }
    if (cmd->argc < 2) {
        resp_error(out, "ERR wrong number of arguments for 'watch' command");
        return ST_OK;
    }
    for (int i = 1; i < cmd->argc; i++) {
        const Str *key = &cmd->argv[i];
        int64_t version = db_version(key);
        size_t w = 0;
        while (w < c->nwatched && !str_same(&c->watched[w].key, key)) {
            w++;
        }
        if (w == c->nwatched) {
            if (c->nwatched == c->capwatched) {
                c->capwatched = c->capwatched ? c->capwatched * 2 : 4;
                c->watched = xrealloc(c->watched, c->capwatched * sizeof(Watch));
            }
            c->watched[w].key = str_dup(key->p, key->len);
            c->nwatched++;
        }
        c->watched[w].version = version;
    }
    resp_simple(out, "OK");
    return ST_OK;
}

static void exec(Client *c, Buf *out) {
    if (!c->in_multi) {
        resp_error(out, "ERR EXEC without MULTI");
        return;
    }
    // Take the queue away from the client first: it's ours to run and free now.
    Cmd *queued = c->queued;
    size_t nqueued = c->nqueued;
    c->queued = NULL;
    c->nqueued = c->capqueued = 0;
    c->in_multi = false;

    if (c->transaction_rejected) {
        client_clear_watches(c);
        resp_error(out, "EXECABORT Transaction discarded because of previous errors.");
    } else {
        // Any change to a watched key since WATCH, even setting it back to the
        // same value, means the transaction was built on stale data.
        bool stale = false;
        for (size_t i = 0; i < c->nwatched; i++) {
            if (db_version(&c->watched[i].key) != c->watched[i].version) {
                stale = true;
            }
        }
        client_clear_watches(c);
        if (stale) {
            resp_null_array(out);
        } else {
            resp_array(out, (long long)nqueued);
            for (size_t i = 0; i < nqueued; i++) {
                if (!execute(c, &queued[i], out)) {
                    resp_null_bulk(out);
                }
            }
        }
    }

    for (size_t i = 0; i < nqueued; i++) {
        cmd_free(&queued[i]);
    }
    free(queued);
}

/* The checks every command goes through, then MULTI and friends, then the command itself. */
static bool handle_locked(Client *c, Cmd *cmd, Buf *out, bool *kept) {
    const Str *name = &cmd->argv[0];
    *kept = false;

    if (!c->authenticated && !str_eq_nocase(name, "AUTH")) {
        resp_error(out, "NOAUTH Authentication required.");
        return true;
    }
    if (c->nchannels > 0 && !allowed_while_subscribed(name)) {
        buf_puts(out, "-ERR Can't execute '");
        for (size_t i = 0; i < name->len; i++) {
            char ch = (char)tolower((unsigned char)name->p[i]);
            buf_append(out, &ch, 1);
        }
        buf_puts(out, "': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context\r\n");
        return true;
    }

    if (str_eq_nocase(name, "MULTI")) {
        if (c->in_multi) {
            resp_error(out, "ERR MULTI calls can not be nested");
            return true;
        }
        c->in_multi = true;
        c->transaction_rejected = false;
        resp_simple(out, "OK");
        return true;
    }
    if (str_eq_nocase(name, "EXEC")) {
        exec(c, out);
        return true;
    }
    if (str_eq_nocase(name, "DISCARD")) {
        if (!c->in_multi) {
            resp_error(out, "ERR DISCARD without MULTI");
            return true;
        }
        client_clear_queue(c);
        client_clear_watches(c);
        resp_simple(out, "OK");
        return true;
    }
    if (str_eq_nocase(name, "WATCH")) {
        watch(c, cmd, out);
        return true;
    }
    if (str_eq_nocase(name, "UNWATCH")) {
        client_clear_watches(c);
        resp_simple(out, "OK");
        return true;
    }

    if (c->in_multi) {
        if (find_command(name) == NULL) {
            // Redis refuses the whole transaction once a command in it can't even be queued.
            c->transaction_rejected = true;
            unknown_command(out, name);
            return true;
        }
        if (c->nqueued == c->capqueued) {
            c->capqueued = c->capqueued ? c->capqueued * 2 : 8;
            c->queued = xrealloc(c->queued, c->capqueued * sizeof(Cmd));
        }
        c->queued[c->nqueued++] = *cmd;
        *kept = true;
        resp_simple(out, "QUEUED");
        return true;
    }
    return execute(c, cmd, out);
}

bool commands_handle(Client *c, Cmd *cmd, Buf *out) {
    bool kept;
    pthread_mutex_lock(&g_lock);
    bool reply = handle_locked(c, cmd, out, &kept);
    pthread_mutex_unlock(&g_lock);
    if (!kept) {
        cmd_free(cmd);
    }
    return reply;
}

void commands_execute_from_master(Client *master, Cmd *cmd) {
    Buf discard = {0};
    pthread_mutex_lock(&g_lock);
    execute(master, cmd, &discard);
    pthread_mutex_unlock(&g_lock);
    buf_free(&discard);
}

void commands_disconnected(Client *c) {
    pthread_mutex_lock(&g_lock);
    pubsub_unsubscribe_all(c);
    repl_forget(c);
    client_release(c);
    pthread_mutex_unlock(&g_lock);
}

bool resolve_range(long long start, long long stop, long long length, long long *from, long long *to) {
    if (start < 0) {
        start = length + start > 0 ? length + start : 0;
    }
    if (stop < 0) {
        stop = length + stop;
    }
    if (stop > length - 1) {
        stop = length - 1;
    }
    if (start >= length || start > stop) {
        return false;
    }
    *from = start;
    *to = stop;
    return true;
}
