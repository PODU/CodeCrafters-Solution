#include "environment.h"

#include "reporter.h"

Environment *new_environment(Environment *enclosing) {
    Environment *env = xmalloc(sizeof(Environment));
    env->enclosing = enclosing;
    table_init(&env->values);
    return env;
}

void env_define(Environment *env, const char *name, Value value) {
    table_set(&env->values, name, value);
}

Value env_get(Environment *env, const Token *name) {
    for (Environment *e = env; e != NULL; e = e->enclosing) {
        Value value;
        if (table_get(&e->values, name->lexeme, &value)) {
            return value;
        }
    }
    runtime_error(name, "Undefined variable '%s'.", name->lexeme);
    return nil_value();
}

void env_assign(Environment *env, const Token *name, Value value) {
    for (Environment *e = env; e != NULL; e = e->enclosing) {
        if (table_has(&e->values, name->lexeme)) {
            table_set(&e->values, name->lexeme, value);
            return;
        }
    }
    runtime_error(name, "Undefined variable '%s'.", name->lexeme);
}

static Environment *ancestor(Environment *env, int distance) {
    for (int i = 0; i < distance; i++) {
        env = env->enclosing;
    }
    return env;
}

Value env_get_at(Environment *env, int distance, const char *name) {
    Value value = nil_value();
    table_get(&ancestor(env, distance)->values, name, &value);
    return value;
}

void env_assign_at(Environment *env, int distance, const char *name, Value value) {
    table_set(&ancestor(env, distance)->values, name, value);
}
