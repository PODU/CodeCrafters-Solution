#include <stdlib.h>
#include <string.h>

#include "commands.h"

/* Each channel's subscribers, in the order they joined. Each one holds a reference. */
typedef struct {
    Client **clients;
    size_t len, cap;
} Subscribers;

static Dict channels; /* channel -> Subscribers* */

void pubsub_init(void) {
    dict_init(&channels);
}

static bool client_in(const Client *c, const char *channel, size_t len, size_t *at) {
    for (size_t i = 0; i < c->nchannels; i++) {
        if (c->channels[i].len == len && (len == 0 || memcmp(c->channels[i].p, channel, len) == 0)) {
            if (at != NULL) {
                *at = i;
            }
            return true;
        }
    }
    return false;
}

static void join(Client *c, const Str *channel) {
    if (!client_in(c, channel->p, channel->len, NULL)) {
        if (c->nchannels == c->capchannels) {
            c->capchannels = c->capchannels ? c->capchannels * 2 : 4;
            c->channels = xrealloc(c->channels, c->capchannels * sizeof(Str));
        }
        c->channels[c->nchannels++] = str_dup(channel->p, channel->len);
    }
    DictEntry *e = dict_add(&channels, channel->p, channel->len, NULL);
    if (e->val == NULL) {
        e->val = xcalloc(1, sizeof(Subscribers));
    }
    Subscribers *subs = e->val;
    for (size_t i = 0; i < subs->len; i++) {
        if (subs->clients[i] == c) {
            return;
        }
    }
    if (subs->len == subs->cap) {
        subs->cap = subs->cap ? subs->cap * 2 : 4;
        subs->clients = xrealloc(subs->clients, subs->cap * sizeof(Client *));
    }
    subs->clients[subs->len++] = c;
    client_retain(c);
}

/* channel may point into c->channels, so it's only freed at the very end. */
static void leave(Client *c, const char *channel, size_t len) {
    DictEntry *e = dict_find(&channels, channel, len);
    if (e != NULL) {
        Subscribers *subs = e->val;
        for (size_t i = 0; i < subs->len; i++) {
            if (subs->clients[i] == c) {
                memmove(&subs->clients[i], &subs->clients[i + 1], (subs->len - i - 1) * sizeof(Client *));
                subs->len--;
                client_release(c); // never the last reference: the connection still holds one
                break;
            }
        }
        if (subs->len == 0) {
            free(subs->clients);
            free(subs);
            dict_remove(&channels, channel, len);
        }
    }
    size_t at;
    if (client_in(c, channel, len, &at)) {
        Str gone = c->channels[at];
        memmove(&c->channels[at], &c->channels[at + 1], (c->nchannels - at - 1) * sizeof(Str));
        c->nchannels--;
        str_free(&gone);
    }
}

static void confirmation(Buf *out, const char *kind, const Str *channel, const Client *c) {
    resp_array(out, 3);
    resp_bulk_cstr(out, kind);
    resp_bulk_str(out, channel);
    resp_int(out, (long long)c->nchannels);
}

/* One confirmation per channel, all sent back together. */
Status cmd_subscribe(Client *c, Cmd *cmd, Buf *out) {
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    for (int i = 1; i < cmd->argc; i++) {
        join(c, &cmd->argv[i]);
        confirmation(out, "subscribe", &cmd->argv[i], c);
    }
    return ST_OK;
}

Status cmd_unsubscribe(Client *c, Cmd *cmd, Buf *out) {
    if (cmd->argc > 1) {
        for (int i = 1; i < cmd->argc; i++) {
            leave(c, cmd->argv[i].p, cmd->argv[i].len);
            confirmation(out, "unsubscribe", &cmd->argv[i], c);
        }
        return ST_OK;
    }
    // With no channels named, it means every channel we're in.
    if (c->nchannels == 0) {
        resp_array(out, 3);
        resp_bulk_cstr(out, "unsubscribe");
        resp_null_bulk(out);
        resp_int(out, 0);
        return ST_OK;
    }
    while (c->nchannels > 0) {
        Str channel = str_dup(c->channels[0].p, c->channels[0].len);
        leave(c, channel.p, channel.len);
        confirmation(out, "unsubscribe", &channel, c);
        str_free(&channel);
    }
    return ST_OK;
}

Status cmd_publish(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    const Str *channel = &cmd->argv[1];
    DictEntry *e = dict_find(&channels, channel->p, channel->len);
    Subscribers *subs = e == NULL ? NULL : e->val;
    size_t count = subs == NULL ? 0 : subs->len;
    if (count > 0) {
        Buf message = {0};
        resp_array(&message, 3);
        resp_bulk_cstr(&message, "message");
        resp_bulk_str(&message, channel);
        resp_bulk_str(&message, &cmd->argv[2]);
        for (size_t i = 0; i < count; i++) {
            client_send(subs->clients[i], message.data, message.len);
        }
        buf_free(&message);
    }
    resp_int(out, (long long)count);
    return ST_OK;
}

void pubsub_unsubscribe_all(Client *c) {
    while (c->nchannels > 0) {
        leave(c, c->channels[0].p, c->channels[0].len);
    }
}
