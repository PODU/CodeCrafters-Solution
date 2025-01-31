#ifndef LOX_ENVIRONMENT_H
#define LOX_ENVIRONMENT_H

#include "table.h"
#include "token.h"

/* One scope's variables, plus a link to the scope around it. */
typedef struct Environment Environment;

struct Environment {
    Environment *enclosing;
    Table values;
};

Environment *new_environment(Environment *enclosing);

/* Redefining is fine: at the top level, var a = 1; var a = 2; is allowed. */
void env_define(Environment *env, const char *name, Value value);

/* Dynamic lookup through the chain, used for globals. Runtime error if undefined. */
Value env_get(Environment *env, const Token *name);
void env_assign(Environment *env, const Token *name, Value value);

/* Lookup at a distance the resolver computed. */
Value env_get_at(Environment *env, int distance, const char *name);
void env_assign_at(Environment *env, int distance, const char *name, Value value);

#endif
