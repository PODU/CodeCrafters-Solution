/* Commands about the server itself rather than any data. */
#include <string.h>

#include "commands.h"
#include "config.h"

Status cmd_ping(Client *c, Cmd *cmd, Buf *out) {
    if (c->nchannels > 0) {
        resp_array(out, 2);
        resp_bulk_cstr(out, "pong");
        if (cmd->argc > 1) {
            resp_bulk_str(out, &cmd->argv[1]);
        } else {
            resp_bulk(out, "", 0);
        }
        return ST_OK;
    }
    if (cmd->argc > 1) {
        resp_bulk_str(out, &cmd->argv[1]);
    } else {
        resp_simple(out, "PONG");
    }
    return ST_OK;
}

Status cmd_echo(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    resp_bulk_str(out, &cmd->argv[1]);
    return ST_OK;
}

Status cmd_config(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    if (!str_eq_nocase(&cmd->argv[1], "GET")) {
        buf_puts(out, "-ERR CONFIG subcommand '");
        buf_append(out, cmd->argv[1].p, cmd->argv[1].len);
        buf_puts(out, "' isn't supported\r\n");
        return ST_OK;
    }
    long long found = 0;
    for (int i = 2; i < cmd->argc; i++) {
        if (config_get_n(cmd->argv[i].p, cmd->argv[i].len) != NULL) {
            found++;
        }
    }
    resp_array(out, found * 2);
    for (int i = 2; i < cmd->argc; i++) {
        const char *value = config_get_n(cmd->argv[i].p, cmd->argv[i].len);
        if (value != NULL) {
            resp_bulk_str(out, &cmd->argv[i]);
            resp_bulk_cstr(out, value);
        }
    }
    return ST_OK;
}

Status cmd_info(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    (void)cmd;
    Buf info = {0};
    repl_info(&info);
    resp_bulk(out, info.data, info.len);
    buf_free(&info);
    return ST_OK;
}

/* redis-cli asks for command docs when it connects. An empty answer keeps it happy. */
Status cmd_command(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    (void)cmd;
    resp_array(out, 0);
    return ST_OK;
}
