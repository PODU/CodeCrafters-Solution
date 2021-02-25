/* Users, their passwords, and AUTH. */
#include <stdlib.h>
#include <string.h>

#include "commands.h"
#include "sha256.h"

typedef struct {
    bool no_password;
    char (*hashes)[65]; /* like Redis, we only ever keep the hash of a password */
    size_t nhashes, caphashes;
} User;

static Dict users; /* name -> User* */

void acl_init(void) {
    dict_init(&users);
    // Out of the box the default user needs no password, so everyone gets in.
    User *user = xcalloc(1, sizeof(User));
    user->no_password = true;
    dict_add(&users, "default", 7, NULL)->val = user;
}

bool acl_passwordless_login(void) {
    User *user = dict_find(&users, "default", 7)->val;
    return user->no_password;
}

static void clear_hashes(User *user) {
    free(user->hashes);
    user->hashes = NULL;
    user->nhashes = user->caphashes = 0;
}

static bool has_hash(const User *user, const char *hash) {
    for (size_t i = 0; i < user->nhashes; i++) {
        if (strcmp(user->hashes[i], hash) == 0) {
            return true;
        }
    }
    return false;
}

/* False for a rule we don't understand. */
static bool apply_rule(User *user, const Str *rule) {
    char hash[65];
    if (rule->len > 0 && rule->p[0] == '>') {
        sha256_hex(rule->p + 1, rule->len - 1, hash);
        if (user->nhashes == user->caphashes) {
            user->caphashes = user->caphashes ? user->caphashes * 2 : 2;
            user->hashes = xrealloc(user->hashes, user->caphashes * sizeof *user->hashes);
        }
        memcpy(user->hashes[user->nhashes++], hash, 65);
        user->no_password = false;
    } else if (rule->len > 0 && rule->p[0] == '<') {
        sha256_hex(rule->p + 1, rule->len - 1, hash);
        for (size_t i = 0; i < user->nhashes; i++) {
            if (strcmp(user->hashes[i], hash) == 0) {
                memmove(user->hashes[i], user->hashes[i + 1], (user->nhashes - i - 1) * sizeof *user->hashes);
                user->nhashes--;
                break;
            }
        }
    } else if (str_eq_nocase(rule, "nopass")) {
        user->no_password = true;
        clear_hashes(user);
    } else if (str_eq_nocase(rule, "resetpass")) {
        user->no_password = false;
        clear_hashes(user);
    } else if (!str_eq_nocase(rule, "on") && !str_eq_nocase(rule, "off")) {
        return false;
    }
    return true;
}

static void describe(Buf *out, const Str *name) {
    DictEntry *e = dict_find(&users, name->p, name->len);
    if (e == NULL) {
        resp_null_bulk(out);
        return;
    }
    User *user = e->val;
    resp_array(out, 4);
    resp_bulk_cstr(out, "flags");
    if (user->no_password) {
        resp_array(out, 1);
        resp_bulk_cstr(out, "nopass");
    } else {
        resp_array(out, 0);
    }
    resp_bulk_cstr(out, "passwords");
    resp_array(out, (long long)user->nhashes);
    for (size_t i = 0; i < user->nhashes; i++) {
        resp_bulk(out, user->hashes[i], 64);
    }
}

Status cmd_acl(Client *c, Cmd *cmd, Buf *out) {
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    const Str *sub = &cmd->argv[1];
    if (str_eq_nocase(sub, "WHOAMI")) {
        resp_bulk_str(out, &c->username);
        return ST_OK;
    }
    if (str_eq_nocase(sub, "GETUSER")) {
        if (cmd->argc < 3) {
            return ST_ARGS;
        }
        describe(out, &cmd->argv[2]);
        return ST_OK;
    }
    if (str_eq_nocase(sub, "SETUSER")) {
        if (cmd->argc < 3) {
            return ST_ARGS;
        }
        const Str *name = &cmd->argv[2];
        DictEntry *e = dict_add(&users, name->p, name->len, NULL);
        if (e->val == NULL) {
            e->val = xcalloc(1, sizeof(User));
        }
        for (int i = 3; i < cmd->argc; i++) {
            if (!apply_rule(e->val, &cmd->argv[i])) {
                buf_puts(out, "-ERR Error in ACL SETUSER modifier '");
                buf_append(out, cmd->argv[i].p, cmd->argv[i].len);
                buf_puts(out, "': Syntax error\r\n");
                return ST_OK;
            }
        }
        resp_simple(out, "OK");
        return ST_OK;
    }
    buf_puts(out, "-ERR unknown subcommand '");
    buf_append(out, sub->p, sub->len);
    buf_puts(out, "'\r\n");
    return ST_OK;
}

/* AUTH password, or AUTH username password. */
Status cmd_auth(Client *c, Cmd *cmd, Buf *out) {
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    Str fallback = {"default", 7};
    const Str *name = cmd->argc > 2 ? &cmd->argv[1] : &fallback;
    const Str *password = &cmd->argv[cmd->argc - 1];

    DictEntry *e = dict_find(&users, name->p, name->len);
    User *user = e == NULL ? NULL : e->val;
    bool ok = false;
    if (user != NULL) {
        ok = user->no_password;
        if (!ok) {
            char hash[65];
            sha256_hex(password->p, password->len, hash);
            ok = has_hash(user, hash);
        }
    }
    if (!ok) {
        resp_error(out, "WRONGPASS invalid username-password pair or user is disabled.");
        return ST_OK;
    }
    c->authenticated = true;
    str_free(&c->username);
    c->username = str_dup(name->p, name->len);
    resp_simple(out, "OK");
    return ST_OK;
}
