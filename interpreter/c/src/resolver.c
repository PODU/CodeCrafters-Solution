#include "resolver.h"

#include "reporter.h"
#include "table.h"

typedef enum { FUNCTION_NONE, FUNCTION_FUNCTION, FUNCTION_METHOD, FUNCTION_INITIALIZER } FunctionKind;

typedef enum { CLASS_NONE, CLASS_CLASS, CLASS_SUBCLASS } ClassKind;

/* Each scope maps a name to whether its initializer has finished. Globals aren't tracked. */
static struct {
    Table *items;
    int count;
    int capacity;
} scopes;

static FunctionKind current_function = FUNCTION_NONE;
static ClassKind current_class = CLASS_NONE;

static void resolve_stmt(Stmt *stmt);
static void resolve_expr(Expr *expr);

static void resolve_stmts(StmtList *list) {
    for (int i = 0; i < list->count; i++) {
        resolve_stmt(list->items[i]);
    }
}

static void begin_scope(void) {
    Table table;
    table_init(&table);
    LIST_PUSH(scopes, table);
}

static void end_scope(void) {
    scopes.count--;
    free(scopes.items[scopes.count].entries);
}

static Table *innermost(void) {
    return &scopes.items[scopes.count - 1];
}

/* Declared but not ready yet, so its own initializer can't read it. */
static void declare(Token *name) {
    if (scopes.count == 0) {
        return;
    }
    Table *scope = innermost();
    if (table_has(scope, name->lexeme)) {
        report_token_error(name, "Already a variable with this name in this scope.");
    }
    table_set(scope, name->lexeme, bool_value(false));
}

static void define(Token *name) {
    if (scopes.count > 0) {
        table_set(innermost(), name->lexeme, bool_value(true));
    }
}

/* Records how many scopes out the name lives. Nothing found means it's a global. */
static void resolve_local(Expr *expr, const char *name) {
    for (int i = scopes.count - 1; i >= 0; i--) {
        if (table_has(&scopes.items[i], name)) {
            expr->depth = scopes.count - 1 - i;
            return;
        }
    }
}

static void resolve_function(Stmt *function, FunctionKind kind) {
    FunctionKind enclosing = current_function;
    current_function = kind;
    begin_scope();
    for (int i = 0; i < function->as.function.params.count; i++) {
        declare(function->as.function.params.items[i]);
        define(function->as.function.params.items[i]);
    }
    resolve_stmts(&function->as.function.body);
    end_scope();
    current_function = enclosing;
}

static void resolve_class(Stmt *stmt) {
    ClassKind enclosing = current_class;
    current_class = CLASS_CLASS;
    declare(stmt->as.class_stmt.name);
    define(stmt->as.class_stmt.name);

    Expr *superclass = stmt->as.class_stmt.superclass;
    if (superclass != NULL) {
        if (superclass->as.variable.name->lexeme == stmt->as.class_stmt.name->lexeme) {
            report_token_error(superclass->as.variable.name, "A class can't inherit from itself.");
        }
        current_class = CLASS_SUBCLASS;
        resolve_expr(superclass);
        /* Methods of a subclass sit inside an extra scope that holds "super". */
        begin_scope();
        table_set(innermost(), intern_cstr("super"), bool_value(true));
    }

    begin_scope();
    table_set(innermost(), intern_cstr("this"), bool_value(true));
    const char *init = intern_cstr("init");
    for (int i = 0; i < stmt->as.class_stmt.methods.count; i++) {
        Stmt *method = stmt->as.class_stmt.methods.items[i];
        FunctionKind kind = method->as.function.name->lexeme == init ? FUNCTION_INITIALIZER : FUNCTION_METHOD;
        resolve_function(method, kind);
    }
    end_scope();

    if (superclass != NULL) {
        end_scope();
    }
    current_class = enclosing;
}

static void resolve_stmt(Stmt *stmt) {
    switch (stmt->kind) {
        case STMT_BLOCK:
            begin_scope();
            resolve_stmts(&stmt->as.block.statements);
            end_scope();
            break;
        case STMT_VAR:
            declare(stmt->as.var.name);
            if (stmt->as.var.initializer != NULL) {
                resolve_expr(stmt->as.var.initializer);
            }
            define(stmt->as.var.name);
            break;
        case STMT_FUNCTION:
            /* Defined before the body is resolved, so a function can call itself. */
            declare(stmt->as.function.name);
            define(stmt->as.function.name);
            resolve_function(stmt, FUNCTION_FUNCTION);
            break;
        case STMT_CLASS:
            resolve_class(stmt);
            break;
        case STMT_EXPRESSION:
            resolve_expr(stmt->as.expression.expression);
            break;
        case STMT_IF:
            resolve_expr(stmt->as.if_stmt.condition);
            resolve_stmt(stmt->as.if_stmt.then_branch);
            if (stmt->as.if_stmt.else_branch != NULL) {
                resolve_stmt(stmt->as.if_stmt.else_branch);
            }
            break;
        case STMT_PRINT:
            resolve_expr(stmt->as.print.expression);
            break;
        case STMT_RETURN:
            if (current_function == FUNCTION_NONE) {
                report_token_error(stmt->as.return_stmt.keyword, "Can't return from top-level code.");
            }
            if (stmt->as.return_stmt.value != NULL) {
                if (current_function == FUNCTION_INITIALIZER) {
                    report_token_error(stmt->as.return_stmt.keyword, "Can't return a value from an initializer.");
                }
                resolve_expr(stmt->as.return_stmt.value);
            }
            break;
        case STMT_WHILE:
            resolve_expr(stmt->as.while_stmt.condition);
            resolve_stmt(stmt->as.while_stmt.body);
            break;
    }
}

static void resolve_expr(Expr *expr) {
    switch (expr->kind) {
        case EXPR_VARIABLE: {
            Value ready;
            if (scopes.count > 0 && table_get(innermost(), expr->as.variable.name->lexeme, &ready) &&
                !ready.as.boolean) {
                report_token_error(expr->as.variable.name, "Can't read local variable in its own initializer.");
            }
            resolve_local(expr, expr->as.variable.name->lexeme);
            break;
        }
        case EXPR_ASSIGN:
            resolve_expr(expr->as.assign.value);
            resolve_local(expr, expr->as.assign.name->lexeme);
            break;
        case EXPR_BINARY:
        case EXPR_LOGICAL:
            resolve_expr(expr->as.binary.left);
            resolve_expr(expr->as.binary.right);
            break;
        case EXPR_CALL:
            resolve_expr(expr->as.call.callee);
            for (int i = 0; i < expr->as.call.arguments.count; i++) {
                resolve_expr(expr->as.call.arguments.items[i]);
            }
            break;
        case EXPR_GET:
            resolve_expr(expr->as.get.object);
            break;
        case EXPR_SET:
            resolve_expr(expr->as.set.value);
            resolve_expr(expr->as.set.object);
            break;
        case EXPR_GROUPING:
            resolve_expr(expr->as.grouping.expression);
            break;
        case EXPR_UNARY:
            resolve_expr(expr->as.unary.right);
            break;
        case EXPR_LITERAL:
            break;
        case EXPR_THIS:
            if (current_class == CLASS_NONE) {
                report_token_error(expr->as.this_expr.keyword, "Can't use 'this' outside of a class.");
            } else {
                resolve_local(expr, expr->as.this_expr.keyword->lexeme);
            }
            break;
        case EXPR_SUPER:
            if (current_class == CLASS_NONE) {
                report_token_error(expr->as.super_expr.keyword, "Can't use 'super' outside of a class.");
            } else if (current_class != CLASS_SUBCLASS) {
                report_token_error(expr->as.super_expr.keyword, "Can't use 'super' in a class with no superclass.");
            } else {
                resolve_local(expr, expr->as.super_expr.keyword->lexeme);
            }
            break;
    }
}

void resolve_program(StmtList *program) {
    resolve_stmts(program);
}
