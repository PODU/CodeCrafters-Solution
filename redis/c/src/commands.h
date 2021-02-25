#ifndef REDIS_COMMANDS_H
#define REDIS_COMMANDS_H

#include <stdbool.h>

#include "client.h"
#include "db.h"
#include "resp.h"
#include "util.h"

/*
 * What a handler tells the dispatcher. ST_OK means it appended a reply (which
 * may itself be an error reply). The others make the dispatcher discard
 * whatever was appended and send the matching generic error instead, or
 * nothing at all for ST_NONE.
 */
typedef enum {
    ST_OK,
    ST_NONE,
    ST_ARGS,      /* ERR wrong number of arguments for '<name>' command */
    ST_NOT_INT,   /* ERR value is not an integer or out of range */
    ST_WRONGTYPE, /* WRONGTYPE Operation against a key holding the wrong kind of value */
} Status;

typedef Status (*Handler)(Client *c, Cmd *cmd, Buf *out);

/* Looks a key up for a handler, bailing out of the handler on a type mismatch. */
#define LOOKUP(var, key, type)                                  \
    Value *var;                                                 \
    do {                                                        \
        bool wrong_type_;                                       \
        var = db_get_typed((key), (type), &wrong_type_);        \
        if (wrong_type_) {                                      \
            return ST_WRONGTYPE;                                \
        }                                                       \
    } while (0)

void commands_init(void);
/* Loads the AOF when it's switched on, and the RDB snapshot otherwise. */
void commands_restore(void);
/* Runs one command from a client, taking ownership of it. False when there's nothing to send back. */
bool commands_handle(Client *c, Cmd *cmd, Buf *out);
/* Commands from our master: no auth, no transactions, and nothing is sent back. */
void commands_execute_from_master(Client *master, Cmd *cmd);
void commands_disconnected(Client *c);
/* Hands a write to the AOF and to any replicas. Caller holds g_lock. */
void record_write(int argc, const Str *argv);

/* Handlers, grouped by file. */
Status cmd_ping(Client *c, Cmd *cmd, Buf *out);
Status cmd_echo(Client *c, Cmd *cmd, Buf *out);
Status cmd_config(Client *c, Cmd *cmd, Buf *out);
Status cmd_info(Client *c, Cmd *cmd, Buf *out);
Status cmd_command(Client *c, Cmd *cmd, Buf *out);

Status cmd_set(Client *c, Cmd *cmd, Buf *out);
Status cmd_get(Client *c, Cmd *cmd, Buf *out);
Status cmd_del(Client *c, Cmd *cmd, Buf *out);
Status cmd_incr(Client *c, Cmd *cmd, Buf *out);
Status cmd_type(Client *c, Cmd *cmd, Buf *out);
Status cmd_keys(Client *c, Cmd *cmd, Buf *out);

Status cmd_setbit(Client *c, Cmd *cmd, Buf *out);
Status cmd_getbit(Client *c, Cmd *cmd, Buf *out);
Status cmd_strlen(Client *c, Cmd *cmd, Buf *out);
Status cmd_bitcount(Client *c, Cmd *cmd, Buf *out);
Status cmd_bitop(Client *c, Cmd *cmd, Buf *out);

Status cmd_rpush(Client *c, Cmd *cmd, Buf *out);
Status cmd_lpush(Client *c, Cmd *cmd, Buf *out);
Status cmd_lrange(Client *c, Cmd *cmd, Buf *out);
Status cmd_llen(Client *c, Cmd *cmd, Buf *out);
Status cmd_lpop(Client *c, Cmd *cmd, Buf *out);
Status cmd_blpop(Client *c, Cmd *cmd, Buf *out);

Status cmd_xadd(Client *c, Cmd *cmd, Buf *out);
Status cmd_xrange(Client *c, Cmd *cmd, Buf *out);
Status cmd_xread(Client *c, Cmd *cmd, Buf *out);

Status cmd_zadd(Client *c, Cmd *cmd, Buf *out);
Status cmd_zrank(Client *c, Cmd *cmd, Buf *out);
Status cmd_zrange(Client *c, Cmd *cmd, Buf *out);
Status cmd_zcard(Client *c, Cmd *cmd, Buf *out);
Status cmd_zscore(Client *c, Cmd *cmd, Buf *out);
Status cmd_zrem(Client *c, Cmd *cmd, Buf *out);

Status cmd_geoadd(Client *c, Cmd *cmd, Buf *out);
Status cmd_geopos(Client *c, Cmd *cmd, Buf *out);
Status cmd_geodist(Client *c, Cmd *cmd, Buf *out);
Status cmd_geosearch(Client *c, Cmd *cmd, Buf *out);

Status cmd_subscribe(Client *c, Cmd *cmd, Buf *out);
Status cmd_unsubscribe(Client *c, Cmd *cmd, Buf *out);
Status cmd_publish(Client *c, Cmd *cmd, Buf *out);

Status cmd_acl(Client *c, Cmd *cmd, Buf *out);
Status cmd_auth(Client *c, Cmd *cmd, Buf *out);

Status cmd_replconf(Client *c, Cmd *cmd, Buf *out);
Status cmd_psync(Client *c, Cmd *cmd, Buf *out);
Status cmd_wait(Client *c, Cmd *cmd, Buf *out);

/* Shared helpers. */
/* Redis-style inclusive start/stop, negatives counting from the end. False when the range is empty. */
bool resolve_range(long long start, long long stop, long long length, long long *from, long long *to);

/* pubsub.c */
void pubsub_init(void);
void pubsub_unsubscribe_all(Client *c);

/* acl.c */
void acl_init(void);
bool acl_passwordless_login(void);

/* replication.c */
void repl_init(bool is_replica);
void repl_info(Buf *out);
void repl_propagate(int argc, const Str *argv);
void repl_forget(Client *c);
/* Starts the thread that connects to our master and follows it. */
void repl_start_link(const char *replica_of, int our_port);

/* rdb.c: 0 on success (a missing file counts), -1 on a malformed file. */
int rdb_load_file(const char *path);
int rdb_load_bytes(const unsigned char *data, size_t len);

/* aof.c */
typedef void (*ReplayFn)(Cmd *cmd);
/* Sets up the directory, manifest and file if they're missing, and replays what's already there. */
int aof_open(ReplayFn replay);
void aof_append(int argc, const Str *argv);
bool aof_enabled(void);

/* server.c */
int server_run(void);

#endif
