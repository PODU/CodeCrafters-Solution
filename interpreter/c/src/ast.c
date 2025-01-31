#include "ast.h"

#include "numbers.h"
#include "object.h"

Expr *new_expr(ExprKind kind) {
    Expr *expr = xcalloc(1, sizeof(Expr));
    expr->kind = kind;
    expr->depth = -1;
    return expr;
}

Stmt *new_stmt(StmtKind kind) {
    Stmt *stmt = xcalloc(1, sizeof(Stmt));
    stmt->kind = kind;
    return stmt;
}

static void put_token(StrBuf *sb, const Token *token) {
    sb_append(sb, token->lexeme, token->lexeme_length);
}

static void print_literal(StrBuf *sb, Value value) {
    if (value.type == VAL_NUMBER) {
        char buffer[NUMBER_BUFFER_SIZE];
        number_literal(value.as.number, buffer);
        sb_puts(sb, buffer);
    } else {
        value_stringify(sb, value); /* nil, true, false, or the raw string */
    }
}

void ast_print(StrBuf *sb, const Expr *expr) {
    switch (expr->kind) {
        case EXPR_BINARY:
        case EXPR_LOGICAL:
            sb_putc(sb, '(');
            put_token(sb, expr->as.binary.op);
            sb_putc(sb, ' ');
            ast_print(sb, expr->as.binary.left);
            sb_putc(sb, ' ');
            ast_print(sb, expr->as.binary.right);
            sb_putc(sb, ')');
            break;
        case EXPR_GROUPING:
            sb_puts(sb, "(group ");
            ast_print(sb, expr->as.grouping.expression);
            sb_putc(sb, ')');
            break;
        case EXPR_UNARY:
            sb_putc(sb, '(');
            put_token(sb, expr->as.unary.op);
            sb_putc(sb, ' ');
            ast_print(sb, expr->as.unary.right);
            sb_putc(sb, ')');
            break;
        case EXPR_LITERAL:
            print_literal(sb, expr->as.literal.value);
            break;
        case EXPR_VARIABLE:
            put_token(sb, expr->as.variable.name);
            break;
        case EXPR_ASSIGN:
            sb_puts(sb, "(= ");
            put_token(sb, expr->as.assign.name);
            sb_putc(sb, ' ');
            ast_print(sb, expr->as.assign.value);
            sb_putc(sb, ')');
            break;
        case EXPR_CALL:
            sb_puts(sb, "(call ");
            ast_print(sb, expr->as.call.callee);
            for (int i = 0; i < expr->as.call.arguments.count; i++) {
                sb_putc(sb, ' ');
                ast_print(sb, expr->as.call.arguments.items[i]);
            }
            sb_putc(sb, ')');
            break;
        case EXPR_GET:
            sb_puts(sb, "(. ");
            ast_print(sb, expr->as.get.object);
            sb_putc(sb, ' ');
            put_token(sb, expr->as.get.name);
            sb_putc(sb, ')');
            break;
        case EXPR_SET:
            sb_puts(sb, "(= ");
            ast_print(sb, expr->as.set.object);
            sb_putc(sb, ' ');
            put_token(sb, expr->as.set.name);
            sb_putc(sb, ' ');
            ast_print(sb, expr->as.set.value);
            sb_putc(sb, ')');
            break;
        case EXPR_THIS:
            sb_puts(sb, "this");
            break;
        case EXPR_SUPER:
            sb_puts(sb, "(super ");
            put_token(sb, expr->as.super_expr.method);
            sb_putc(sb, ')');
            break;
    }
}
