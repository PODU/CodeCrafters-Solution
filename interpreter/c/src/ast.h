#ifndef LOX_AST_H
#define LOX_AST_H

#include "token.h"
#include "value.h"

typedef struct Expr Expr;
typedef struct Stmt Stmt;

typedef struct {
    Expr **items;
    int count;
    int capacity;
} ExprList;

typedef struct {
    Stmt **items;
    int count;
    int capacity;
} StmtList;

typedef struct {
    Token **items;
    int count;
    int capacity;
} TokenList;

typedef enum {
    EXPR_ASSIGN,
    EXPR_BINARY,
    EXPR_CALL,
    EXPR_GET,
    EXPR_GROUPING,
    EXPR_LITERAL,
    EXPR_LOGICAL,
    EXPR_SET,
    EXPR_SUPER,
    EXPR_THIS,
    EXPR_UNARY,
    EXPR_VARIABLE
} ExprKind;

/*
 * depth is filled in by the resolver for variable-like nodes (Variable,
 * Assign, This, Super): how many scopes out the name lives, or -1 for a
 * global. Storing it in the node keys it by node identity.
 */
struct Expr {
    ExprKind kind;
    int depth;
    union {
        struct { Token *name; Expr *value; } assign;
        struct { Expr *left; Token *op; Expr *right; } binary; /* also used by Logical */
        struct { Expr *callee; Token *paren; ExprList arguments; } call;
        struct { Expr *object; Token *name; } get;
        struct { Expr *expression; } grouping;
        struct { Value value; } literal;
        struct { Expr *object; Token *name; Expr *value; } set;
        struct { Token *keyword; Token *method; } super_expr;
        struct { Token *keyword; } this_expr;
        struct { Token *op; Expr *right; } unary;
        struct { Token *name; } variable;
    } as;
};

typedef enum {
    STMT_BLOCK,
    STMT_CLASS,
    STMT_EXPRESSION,
    STMT_FUNCTION,
    STMT_IF,
    STMT_PRINT,
    STMT_RETURN,
    STMT_VAR,
    STMT_WHILE
} StmtKind;

struct Stmt {
    StmtKind kind;
    union {
        struct { StmtList statements; } block;
        struct { Token *name; Expr *superclass; StmtList methods; } class_stmt; /* superclass may be NULL */
        struct { Expr *expression; } expression;
        struct { Token *name; TokenList params; StmtList body; } function;
        struct { Expr *condition; Stmt *then_branch; Stmt *else_branch; } if_stmt; /* else may be NULL */
        struct { Expr *expression; } print;
        struct { Token *keyword; Expr *value; } return_stmt; /* value may be NULL */
        struct { Token *name; Expr *initializer; } var; /* initializer may be NULL */
        struct { Expr *condition; Stmt *body; } while_stmt;
    } as;
};

Expr *new_expr(ExprKind kind);
Stmt *new_stmt(StmtKind kind);

/* Lisp-style rendering for the parse command, like (* (- 1.0) (group 2.0)). */
void ast_print(StrBuf *sb, const Expr *expr);

#endif
