#include "parser.h"

#include <setjmp.h>

#include "object.h"
#include "reporter.h"

/*
 * A recursive descent parser: one function per grammar rule, from lowest
 * precedence (assignment) down to the tightest (primary). A parse error
 * longjmps back to the innermost declaration(), which skips ahead to the
 * next statement, so one mistake doesn't hide the others.
 */

#define MAX_ARGUMENTS 255

static TokenArray *tokens;
static int current;
static jmp_buf *panic_target;

static Expr *expression(void);
static Stmt *declaration(void);
static Stmt *statement(void);

static Token *peek(void) {
    return &tokens->items[current];
}

static Token *previous(void) {
    return &tokens->items[current - 1];
}

static bool is_at_end(void) {
    return peek()->type == TOKEN_EOF;
}

static bool check(TokenType type) {
    return !is_at_end() && peek()->type == type;
}

static Token *advance(void) {
    if (!is_at_end()) {
        current++;
    }
    return previous();
}

static bool match(TokenType type) {
    if (check(type)) {
        advance();
        return true;
    }
    return false;
}

/* Reports the error and unwinds to the nearest recovery point. */
static void fail(Token *token, const char *message) {
    report_token_error(token, message);
    longjmp(*panic_target, 1);
}

static Token *consume(TokenType type, const char *message) {
    if (check(type)) {
        return advance();
    }
    fail(peek(), message);
    return NULL;
}

/* Skips tokens until we're probably at the start of a fresh statement. */
static void synchronize(void) {
    advance();
    while (!is_at_end()) {
        if (previous()->type == TOKEN_SEMICOLON) {
            return;
        }
        switch (peek()->type) {
            case TOKEN_CLASS:
            case TOKEN_FUN:
            case TOKEN_VAR:
            case TOKEN_FOR:
            case TOKEN_IF:
            case TOKEN_WHILE:
            case TOKEN_PRINT:
            case TOKEN_RETURN:
                return;
            default:
                advance();
        }
    }
}

/* Expressions, from loosest binding to tightest. */

static Expr *binary_node(ExprKind kind, Expr *left, Token *op, Expr *right) {
    Expr *expr = new_expr(kind);
    expr->as.binary.left = left;
    expr->as.binary.op = op;
    expr->as.binary.right = right;
    return expr;
}

static Expr *primary(void) {
    if (match(TOKEN_FALSE)) {
        Expr *expr = new_expr(EXPR_LITERAL);
        expr->as.literal.value = bool_value(false);
        return expr;
    }
    if (match(TOKEN_TRUE)) {
        Expr *expr = new_expr(EXPR_LITERAL);
        expr->as.literal.value = bool_value(true);
        return expr;
    }
    if (match(TOKEN_NIL)) {
        Expr *expr = new_expr(EXPR_LITERAL);
        expr->as.literal.value = nil_value();
        return expr;
    }
    if (match(TOKEN_NUMBER)) {
        Expr *expr = new_expr(EXPR_LITERAL);
        expr->as.literal.value = number_value(previous()->number);
        return expr;
    }
    if (match(TOKEN_STRING)) {
        Expr *expr = new_expr(EXPR_LITERAL);
        Token *token = previous();
        expr->as.literal.value = obj_value((Obj *)new_string(token->string, token->string_length));
        return expr;
    }
    if (match(TOKEN_SUPER)) {
        Token *keyword = previous();
        consume(TOKEN_DOT, "Expect '.' after 'super'.");
        Token *method = consume(TOKEN_IDENTIFIER, "Expect superclass method name.");
        Expr *expr = new_expr(EXPR_SUPER);
        expr->as.super_expr.keyword = keyword;
        expr->as.super_expr.method = method;
        return expr;
    }
    if (match(TOKEN_THIS)) {
        Expr *expr = new_expr(EXPR_THIS);
        expr->as.this_expr.keyword = previous();
        return expr;
    }
    if (match(TOKEN_IDENTIFIER)) {
        Expr *expr = new_expr(EXPR_VARIABLE);
        expr->as.variable.name = previous();
        return expr;
    }
    if (match(TOKEN_LEFT_PAREN)) {
        Expr *inner = expression();
        consume(TOKEN_RIGHT_PAREN, "Expect ')' after expression.");
        Expr *expr = new_expr(EXPR_GROUPING);
        expr->as.grouping.expression = inner;
        return expr;
    }
    fail(peek(), "Expect expression.");
    return NULL;
}

static Expr *finish_call(Expr *callee) {
    Expr *expr = new_expr(EXPR_CALL);
    expr->as.call.callee = callee;
    if (!check(TOKEN_RIGHT_PAREN)) {
        do {
            if (expr->as.call.arguments.count >= MAX_ARGUMENTS) {
                report_token_error(peek(), "Can't have more than 255 arguments.");
            }
            LIST_PUSH(expr->as.call.arguments, expression());
        } while (match(TOKEN_COMMA));
    }
    expr->as.call.paren = consume(TOKEN_RIGHT_PAREN, "Expect ')' after arguments.");
    return expr;
}

static Expr *call(void) {
    Expr *expr = primary();
    for (;;) {
        if (match(TOKEN_LEFT_PAREN)) {
            expr = finish_call(expr);
        } else if (match(TOKEN_DOT)) {
            Token *name = consume(TOKEN_IDENTIFIER, "Expect property name after '.'.");
            Expr *get = new_expr(EXPR_GET);
            get->as.get.object = expr;
            get->as.get.name = name;
            expr = get;
        } else {
            return expr;
        }
    }
}

static Expr *unary(void) {
    if (match(TOKEN_BANG) || match(TOKEN_MINUS)) {
        Token *op = previous();
        Expr *right = unary();
        Expr *expr = new_expr(EXPR_UNARY);
        expr->as.unary.op = op;
        expr->as.unary.right = right;
        return expr;
    }
    return call();
}

static Expr *factor(void) {
    Expr *expr = unary();
    while (match(TOKEN_SLASH) || match(TOKEN_STAR)) {
        Token *op = previous();
        expr = binary_node(EXPR_BINARY, expr, op, unary());
    }
    return expr;
}

static Expr *term(void) {
    Expr *expr = factor();
    while (match(TOKEN_MINUS) || match(TOKEN_PLUS)) {
        Token *op = previous();
        expr = binary_node(EXPR_BINARY, expr, op, factor());
    }
    return expr;
}

static Expr *comparison(void) {
    Expr *expr = term();
    while (match(TOKEN_GREATER) || match(TOKEN_GREATER_EQUAL) || match(TOKEN_LESS) || match(TOKEN_LESS_EQUAL)) {
        Token *op = previous();
        expr = binary_node(EXPR_BINARY, expr, op, term());
    }
    return expr;
}

static Expr *equality(void) {
    Expr *expr = comparison();
    while (match(TOKEN_BANG_EQUAL) || match(TOKEN_EQUAL_EQUAL)) {
        Token *op = previous();
        expr = binary_node(EXPR_BINARY, expr, op, comparison());
    }
    return expr;
}

static Expr *and_expr(void) {
    Expr *expr = equality();
    while (match(TOKEN_AND)) {
        Token *op = previous();
        expr = binary_node(EXPR_LOGICAL, expr, op, equality());
    }
    return expr;
}

static Expr *or_expr(void) {
    Expr *expr = and_expr();
    while (match(TOKEN_OR)) {
        Token *op = previous();
        expr = binary_node(EXPR_LOGICAL, expr, op, and_expr());
    }
    return expr;
}

static Expr *assignment(void) {
    Expr *target = or_expr();
    if (match(TOKEN_EQUAL)) {
        Token *equals = previous();
        Expr *value = assignment(); /* right associative: a = b = c */
        if (target->kind == EXPR_VARIABLE) {
            Expr *expr = new_expr(EXPR_ASSIGN);
            expr->as.assign.name = target->as.variable.name;
            expr->as.assign.value = value;
            return expr;
        }
        if (target->kind == EXPR_GET) {
            Expr *expr = new_expr(EXPR_SET);
            expr->as.set.object = target->as.get.object;
            expr->as.set.name = target->as.get.name;
            expr->as.set.value = value;
            return expr;
        }
        report_token_error(equals, "Invalid assignment target."); /* reported, not thrown */
    }
    return target;
}

static Expr *expression(void) {
    return assignment();
}

static StmtList block(void) {
    StmtList statements = {0};
    while (!check(TOKEN_RIGHT_BRACE) && !is_at_end()) {
        Stmt *stmt = declaration();
        if (stmt != NULL) {
            LIST_PUSH(statements, stmt);
        }
    }
    consume(TOKEN_RIGHT_BRACE, "Expect '}' after block.");
    return statements;
}

static Stmt *block_of(Stmt *first, Stmt *second) {
    Stmt *stmt = new_stmt(STMT_BLOCK);
    LIST_PUSH(stmt->as.block.statements, first);
    LIST_PUSH(stmt->as.block.statements, second);
    return stmt;
}

static Stmt *expression_statement_of(Expr *expr) {
    Stmt *stmt = new_stmt(STMT_EXPRESSION);
    stmt->as.expression.expression = expr;
    return stmt;
}

static Stmt *function(const char *kind) {
    char message[64];
    snprintf(message, sizeof message, "Expect %s name.", kind);
    Token *name = consume(TOKEN_IDENTIFIER, message);
    snprintf(message, sizeof message, "Expect '(' after %s name.", kind);
    consume(TOKEN_LEFT_PAREN, message);
    Stmt *stmt = new_stmt(STMT_FUNCTION);
    stmt->as.function.name = name;
    if (!check(TOKEN_RIGHT_PAREN)) {
        do {
            if (stmt->as.function.params.count >= MAX_ARGUMENTS) {
                report_token_error(peek(), "Can't have more than 255 parameters.");
            }
            LIST_PUSH(stmt->as.function.params, consume(TOKEN_IDENTIFIER, "Expect parameter name."));
        } while (match(TOKEN_COMMA));
    }
    consume(TOKEN_RIGHT_PAREN, "Expect ')' after parameters.");
    snprintf(message, sizeof message, "Expect '{' before %s body.", kind);
    consume(TOKEN_LEFT_BRACE, message);
    stmt->as.function.body = block();
    return stmt;
}

static Stmt *class_declaration(void) {
    Token *name = consume(TOKEN_IDENTIFIER, "Expect class name.");
    Expr *superclass = NULL;
    if (match(TOKEN_LESS)) {
        consume(TOKEN_IDENTIFIER, "Expect superclass name.");
        superclass = new_expr(EXPR_VARIABLE);
        superclass->as.variable.name = previous();
    }
    consume(TOKEN_LEFT_BRACE, "Expect '{' before class body.");
    Stmt *stmt = new_stmt(STMT_CLASS);
    stmt->as.class_stmt.name = name;
    stmt->as.class_stmt.superclass = superclass;
    while (!check(TOKEN_RIGHT_BRACE) && !is_at_end()) {
        LIST_PUSH(stmt->as.class_stmt.methods, function("method"));
    }
    consume(TOKEN_RIGHT_BRACE, "Expect '}' after class body.");
    return stmt;
}

static Stmt *var_declaration(void) {
    Token *name = consume(TOKEN_IDENTIFIER, "Expect variable name.");
    Expr *initializer = match(TOKEN_EQUAL) ? expression() : NULL;
    consume(TOKEN_SEMICOLON, "Expect ';' after variable declaration.");
    Stmt *stmt = new_stmt(STMT_VAR);
    stmt->as.var.name = name;
    stmt->as.var.initializer = initializer;
    return stmt;
}

/* There's no for loop at runtime. It becomes a while loop wrapped in a block. */
static Stmt *for_statement(void) {
    consume(TOKEN_LEFT_PAREN, "Expect '(' after 'for'.");
    Stmt *initializer;
    if (match(TOKEN_SEMICOLON)) {
        initializer = NULL;
    } else if (match(TOKEN_VAR)) {
        initializer = var_declaration();
    } else {
        Expr *expr = expression();
        consume(TOKEN_SEMICOLON, "Expect ';' after expression.");
        initializer = expression_statement_of(expr);
    }

    Expr *condition;
    if (check(TOKEN_SEMICOLON)) {
        condition = new_expr(EXPR_LITERAL);
        condition->as.literal.value = bool_value(true);
    } else {
        condition = expression();
    }
    consume(TOKEN_SEMICOLON, "Expect ';' after loop condition.");
    Expr *increment = check(TOKEN_RIGHT_PAREN) ? NULL : expression();
    consume(TOKEN_RIGHT_PAREN, "Expect ')' after for clauses.");

    Stmt *body = statement();
    if (increment != NULL) {
        body = block_of(body, expression_statement_of(increment));
    }
    Stmt *loop = new_stmt(STMT_WHILE);
    loop->as.while_stmt.condition = condition;
    loop->as.while_stmt.body = body;
    return initializer == NULL ? loop : block_of(initializer, loop);
}

static Stmt *if_statement(void) {
    consume(TOKEN_LEFT_PAREN, "Expect '(' after 'if'.");
    Expr *condition = expression();
    consume(TOKEN_RIGHT_PAREN, "Expect ')' after if condition.");
    Stmt *then_branch = statement();
    /* An else belongs to the nearest if, which is what grabbing it right here does. */
    Stmt *else_branch = match(TOKEN_ELSE) ? statement() : NULL;
    Stmt *stmt = new_stmt(STMT_IF);
    stmt->as.if_stmt.condition = condition;
    stmt->as.if_stmt.then_branch = then_branch;
    stmt->as.if_stmt.else_branch = else_branch;
    return stmt;
}

static Stmt *return_statement(void) {
    Token *keyword = previous();
    Expr *value = check(TOKEN_SEMICOLON) ? NULL : expression();
    consume(TOKEN_SEMICOLON, "Expect ';' after return value.");
    Stmt *stmt = new_stmt(STMT_RETURN);
    stmt->as.return_stmt.keyword = keyword;
    stmt->as.return_stmt.value = value;
    return stmt;
}

static Stmt *statement(void) {
    if (match(TOKEN_FOR)) {
        return for_statement();
    }
    if (match(TOKEN_IF)) {
        return if_statement();
    }
    if (match(TOKEN_PRINT)) {
        Expr *value = expression();
        consume(TOKEN_SEMICOLON, "Expect ';' after value.");
        Stmt *stmt = new_stmt(STMT_PRINT);
        stmt->as.print.expression = value;
        return stmt;
    }
    if (match(TOKEN_RETURN)) {
        return return_statement();
    }
    if (match(TOKEN_WHILE)) {
        consume(TOKEN_LEFT_PAREN, "Expect '(' after 'while'.");
        Expr *condition = expression();
        consume(TOKEN_RIGHT_PAREN, "Expect ')' after condition.");
        Stmt *body = statement();
        Stmt *stmt = new_stmt(STMT_WHILE);
        stmt->as.while_stmt.condition = condition;
        stmt->as.while_stmt.body = body;
        return stmt;
    }
    if (match(TOKEN_LEFT_BRACE)) {
        Stmt *stmt = new_stmt(STMT_BLOCK);
        stmt->as.block.statements = block();
        return stmt;
    }
    Expr *expr = expression();
    consume(TOKEN_SEMICOLON, "Expect ';' after expression.");
    return expression_statement_of(expr);
}

static Stmt *declaration(void) {
    jmp_buf recovery;
    jmp_buf *enclosing = panic_target;
    panic_target = &recovery;
    if (setjmp(recovery) != 0) {
        panic_target = enclosing;
        synchronize();
        return NULL;
    }
    Stmt *stmt;
    if (match(TOKEN_CLASS)) {
        stmt = class_declaration();
    } else if (match(TOKEN_FUN)) {
        stmt = function("function");
    } else if (match(TOKEN_VAR)) {
        stmt = var_declaration();
    } else {
        stmt = statement();
    }
    panic_target = enclosing;
    return stmt;
}

Expr *parse_expression(TokenArray *token_array) {
    tokens = token_array;
    current = 0;
    jmp_buf recovery;
    panic_target = &recovery;
    if (setjmp(recovery) != 0) {
        panic_target = NULL;
        return NULL;
    }
    Expr *expr = expression();
    panic_target = NULL;
    return expr;
}

StmtList parse_program(TokenArray *token_array) {
    tokens = token_array;
    current = 0;
    StmtList statements = {0};
    while (!is_at_end()) {
        Stmt *stmt = declaration();
        if (stmt != NULL) {
            LIST_PUSH(statements, stmt);
        }
    }
    return statements;
}
