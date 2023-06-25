#include "sql.h"

#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/** WORD is a keyword or a bare name, QUOTED a name in "", `` or [] quotes. */
typedef enum {
    TOKEN_WORD,
    TOKEN_QUOTED,
    TOKEN_STRING,
    TOKEN_NUMBER,
    TOKEN_SYMBOL,
    TOKEN_END,
} TokenKind;

typedef struct {
    TokenKind kind;
    const char *text;
} Token;

/**
 * A parse that goes wrong longjmps back to the sql_parse_* function that
 * started it, which frees the arena and reports the error. The parser lives
 * on the heap, so its fields keep their values across the longjmp.
 */
typedef struct {
    Token *tokens;
    size_t token_count;
    size_t position;
    Arena arena;
    jmp_buf failed;
    char error[SQL_ERROR_SIZE];
} Parser;

static _Noreturn void parse_error(Parser *parser, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(parser->error, sizeof parser->error, format, arguments);
    va_end(arguments);
    longjmp(parser->failed, 1);
}

static bool token_is(const Token *token, const char *keyword) {
    return (token->kind == TOKEN_WORD || token->kind == TOKEN_SYMBOL) && ascii_equals_ignore_case(token->text, keyword);
}

static bool token_is_name(const Token *token) {
    return token->kind == TOKEN_WORD || token->kind == TOKEN_QUOTED;
}

/* Java's Character tests, for ASCII. Bytes from 0x80 up are parts of UTF-8 characters, taken as letters. */

static bool is_space(unsigned char c) {
    return c == ' ' || (c >= 0x09 && c <= 0x0D) || (c >= 0x1C && c <= 0x1F);
}

static bool is_digit(unsigned char c) {
    return c >= '0' && c <= '9';
}

static bool is_letter(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80;
}

static void add_token(Parser *parser, size_t *capacity, TokenKind kind, const char *text, size_t length) {
    parser->tokens = arena_grow(&parser->arena, parser->tokens, parser->token_count, capacity, sizeof *parser->tokens);
    parser->tokens[parser->token_count++] = (Token) { kind, arena_strndup(&parser->arena, text, length) };
}

static void tokenize(Parser *parser, const char *sql) {
    size_t capacity = 0;
    size_t length = strlen(sql);
    size_t i = 0;
    while (i < length) {
        unsigned char c = (unsigned char) sql[i];
        if (is_space(c)) {
            i++;
        } else if (starts_with(sql + i, "--")) {
            const char *end = strchr(sql + i, '\n');
            i = end == NULL ? length : (size_t) (end - sql);
        } else if (c == '\'' || c == '"' || c == '`' || c == '[') {
            char close = c == '[' ? ']' : (char) c;
            Buffer text = { 0 };
            i++;
            while (true) {
                if (i >= length) {
                    buffer_free(&text);
                    parse_error(parser, "unterminated %c in: %s", c, sql);
                }
                char d = sql[i++];
                if (d == close) {
                    // A doubled quote stands for one quote character.
                    if (close != ']' && i < length && sql[i] == close) {
                        buffer_append_byte(&text, (unsigned char) close);
                        i++;
                        continue;
                    }
                    break;
                }
                buffer_append_byte(&text, (unsigned char) d);
            }
            add_token(parser, &capacity, c == '\'' ? TOKEN_STRING : TOKEN_QUOTED, (const char *) text.data, text.length);
            buffer_free(&text);
        } else if (is_digit(c) || (c == '.' && i + 1 < length && is_digit((unsigned char) sql[i + 1]))) {
            size_t start = i;
            while (i < length && (is_letter((unsigned char) sql[i]) || is_digit((unsigned char) sql[i]) || sql[i] == '.')) {
                i++;
            }
            add_token(parser, &capacity, TOKEN_NUMBER, sql + start, i - start);
        } else if (is_letter(c) || c == '_') {
            size_t start = i;
            while (i < length && (is_letter((unsigned char) sql[i]) || is_digit((unsigned char) sql[i])
                    || sql[i] == '_' || sql[i] == '$')) {
                i++;
            }
            add_token(parser, &capacity, TOKEN_WORD, sql + start, i - start);
        } else {
            static const char *const pairs[] = { "<=", ">=", "<>", "!=", "==" };
            size_t symbol_length = 1;
            for (size_t p = 0; p < sizeof pairs / sizeof *pairs; p++) {
                if (starts_with(sql + i, pairs[p])) {
                    symbol_length = 2;
                }
            }
            add_token(parser, &capacity, TOKEN_SYMBOL, sql + i, symbol_length);
            i += symbol_length;
        }
    }
    add_token(parser, &capacity, TOKEN_END, "", 0);
}

static const Token *peek(const Parser *parser) {
    return &parser->tokens[parser->position];
}

static _Noreturn void error_near(Parser *parser, const char *message) {
    const Token *token = peek(parser);
    if (token->kind == TOKEN_END) {
        parse_error(parser, "%s near the end", message);
    }
    parse_error(parser, "%s near \"%s\"", message, token->text);
}

static bool accept(Parser *parser, const char *text) {
    if (token_is(peek(parser), text)) {
        parser->position++;
        return true;
    }
    return false;
}

static void expect(Parser *parser, const char *text) {
    if (!accept(parser, text)) {
        char message[64];
        snprintf(message, sizeof message, "expected %s", text);
        for (char *c = message; *c != '\0'; c++) {
            if (*c >= 'a' && *c <= 'z') {
                *c = (char) (*c - 'a' + 'A');
            }
        }
        error_near(parser, message);
    }
}

static const Token *expect_number(Parser *parser) {
    const Token *token = peek(parser);
    if (token->kind != TOKEN_NUMBER) {
        error_near(parser, "expected a number");
    }
    parser->position++;
    return token;
}

static const char *name(Parser *parser) {
    const Token *token = peek(parser);
    if (!token_is_name(token) && token->kind != TOKEN_STRING) {
        error_near(parser, "expected a name");
    }
    parser->position++;
    return token->text;
}

static void finish(Parser *parser) {
    accept(parser, ";");
    if (peek(parser)->kind != TOKEN_END) {
        error_near(parser, "unexpected text");
    }
}

static void skip_if_not_exists(Parser *parser) {
    if (accept(parser, "IF")) {
        expect(parser, "NOT");
        expect(parser, "EXISTS");
    }
}

/** A name, possibly with a schema in front of it, as in main.apples. */
static const char *qualified_name(Parser *parser) {
    const char *result = name(parser);
    if (accept(parser, ".")) {
        result = name(parser);
    }
    return result;
}

/** Like Long.parseLong, then Double.parseDouble, which say "For input string" when it's neither. */
static Value number(Parser *parser, const char *text) {
    Value value;
    if (!value_parse_number((const unsigned char *) text, strlen(text), &value)) {
        parse_error(parser, "For input string: \"%s\"", text);
    }
    return value;
}

static Expr *new_expr(Parser *parser, ExprKind kind) {
    Expr *expr = arena_alloc(&parser->arena, sizeof *expr);
    *expr = (Expr) { .kind = kind };
    return expr;
}

static Expr *binary(Parser *parser, Operator operator, Expr *left, Expr *right) {
    Expr *expr = new_expr(parser, EXPR_BINARY);
    expr->operator = operator;
    expr->left = left;
    expr->right = right;
    return expr;
}

static Expr *expression(Parser *parser);

static Expr *primary(Parser *parser) {
    const Token *token = peek(parser);
    if (accept(parser, "(")) {
        Expr *inner = expression(parser);
        expect(parser, ")");
        return inner;
    }
    if (accept(parser, "-")) {
        Expr *literal = new_expr(parser, EXPR_LITERAL);
        literal->value = number(parser, expect_number(parser)->text);
        if (literal->value.type == VALUE_INTEGER) {
            literal->value.integer = -literal->value.integer;
        } else {
            literal->value.real = -literal->value.real;
        }
        return literal;
    }
    if (token->kind == TOKEN_STRING) {
        parser->position++;
        Expr *literal = new_expr(parser, EXPR_LITERAL);
        literal->value = value_text(token->text, strlen(token->text));
        return literal;
    }
    if (token->kind == TOKEN_NUMBER) {
        parser->position++;
        Expr *literal = new_expr(parser, EXPR_LITERAL);
        literal->value = number(parser, token->text);
        return literal;
    }
    if (accept(parser, "NULL")) {
        Expr *literal = new_expr(parser, EXPR_LITERAL);
        literal->value = value_null();
        return literal;
    }
    Expr *column = new_expr(parser, EXPR_COLUMN);
    column->name = name(parser);
    if (accept(parser, ".")) {
        column->name = name(parser); // table.column: there's only ever one table, so drop its name
    }
    return column;
}

static Expr *comparison(Parser *parser) {
    static const struct {
        const char *symbol;
        Operator operator;
    } operators[] = {
        { "=", OP_EQUAL }, { "==", OP_EQUAL }, { "!=", OP_NOT_EQUAL }, { "<>", OP_NOT_EQUAL },
        { "<=", OP_LESS_EQUAL }, { ">=", OP_GREATER_EQUAL }, { "<", OP_LESS }, { ">", OP_GREATER },
    };
    Expr *left = primary(parser);
    for (size_t i = 0; i < sizeof operators / sizeof *operators; i++) {
        if (accept(parser, operators[i].symbol)) {
            return binary(parser, operators[i].operator, left, primary(parser));
        }
    }
    return left;
}

// Precedence, loosest first: OR, AND, comparisons.

static Expr *and(Parser *parser) {
    Expr *left = comparison(parser);
    while (accept(parser, "AND")) {
        left = binary(parser, OP_AND, left, comparison(parser));
    }
    return left;
}

static Expr *expression(Parser *parser) {
    Expr *left = and(parser);
    while (accept(parser, "OR")) {
        left = binary(parser, OP_OR, left, and(parser));
    }
    return left;
}

static Expr *result_column(Parser *parser) {
    if (accept(parser, "*")) {
        return new_expr(parser, EXPR_STAR);
    }
    if (token_is(peek(parser), "COUNT") && token_is(&parser->tokens[parser->position + 1], "(")) {
        parser->position += 2;
        expect(parser, "*");
        expect(parser, ")");
        return new_expr(parser, EXPR_COUNT_STAR);
    }
    Expr *column = expression(parser);
    if (accept(parser, "AS")) {
        name(parser); // aliases don't show up in the output, so there's nothing to keep
    }
    return column;
}

static Select select_statement(Parser *parser) {
    Select select = { 0 };
    size_t capacity = 0;
    expect(parser, "SELECT");
    do {
        select.columns = arena_grow(&parser->arena, select.columns, select.column_count, &capacity, sizeof *select.columns);
        select.columns[select.column_count++] = result_column(parser);
    } while (accept(parser, ","));
    expect(parser, "FROM");
    select.table = name(parser);

    if (accept(parser, "WHERE")) {
        select.where = expression(parser);
    }
    if (accept(parser, "LIMIT")) {
        const char *text = expect_number(parser)->text;
        Value limit = number(parser, text);
        if (limit.type != VALUE_INTEGER) {
            parse_error(parser, "For input string: \"%s\"", text);
        }
        select.has_limit = true;
        select.limit = limit.integer;
    }
    return select;
}

static bool is_column_constraint(const Token *token) {
    static const char *const constraints[] = {
        "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
        "COLLATE", "REFERENCES", "GENERATED", "AS",
    };
    for (size_t i = 0; i < sizeof constraints / sizeof *constraints; i++) {
        if (token_is(token, constraints[i])) {
            return true;
        }
    }
    return false;
}

/** The words after a column's name and before its first constraint, like "VARCHAR ( 20 )". */
static const char *declared_type(Parser *parser, const Token *definition, size_t length) {
    Buffer type = { 0 };
    for (size_t i = 1; i < length && !is_column_constraint(&definition[i]); i++) {
        if (type.length > 0) {
            buffer_append_byte(&type, ' ');
        }
        buffer_append_string(&type, definition[i].text);
    }
    const char *result = arena_strndup(&parser->arena, (const char *) type.data, type.length);
    buffer_free(&type);
    return result;
}

/** The tokens of one column or constraint definition, up to the comma or bracket that ends it. */
static const Token *definition_tokens(Parser *parser, size_t *length) {
    const Token *definition = peek(parser);
    *length = 0;
    int depth = 0;
    while (true) {
        const Token *token = peek(parser);
        if (token->kind == TOKEN_END) {
            parse_error(parser, "CREATE TABLE ended early");
        }
        if (depth == 0 && (token_is(token, ",") || token_is(token, ")"))) {
            if (*length == 0) {
                parse_error(parser, "empty column definition");
            }
            return definition;
        }
        if (token_is(token, "(")) {
            depth++;
        } else if (token_is(token, ")")) {
            depth--;
        }
        (*length)++;
        parser->position++;
    }
}

static int index_of(const char **names, size_t count, const char *name) {
    for (size_t i = 0; i < count; i++) {
        if (strcmp(names[i], name) == 0) {
            return (int) i;
        }
    }
    return -1;
}

/**
 * CREATE TABLE name (column type constraints..., table constraints...)
 * Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
 */
static CreateTable create_table(Parser *parser) {
    CreateTable table = { .rowid_alias = -1 };
    expect(parser, "CREATE");
    if (!accept(parser, "TEMP")) {
        accept(parser, "TEMPORARY");
    }
    expect(parser, "TABLE");
    skip_if_not_exists(parser);
    table.name = qualified_name(parser);
    expect(parser, "(");

    size_t capacity = 0, types_capacity = 0, integer_capacity = 0;
    const char **integer_columns = NULL;
    size_t integer_count = 0;
    do {
        size_t length;
        const Token *definition = definition_tokens(parser, &length);
        const Token *first = &definition[0];
        if (token_is(first, "CONSTRAINT") || token_is(first, "PRIMARY") || token_is(first, "UNIQUE")
                || token_is(first, "CHECK") || token_is(first, "FOREIGN")) {
            // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
            if (token_is(first, "PRIMARY") && length == 5
                    && index_of(integer_columns, integer_count, definition[3].text) >= 0) {
                table.rowid_alias = index_of(table.columns, table.column_count, definition[3].text);
            }
            continue;
        }
        table.columns = arena_grow(&parser->arena, table.columns, table.column_count, &capacity, sizeof *table.columns);
        table.types = arena_grow(&parser->arena, table.types, table.column_count, &types_capacity, sizeof *table.types);
        table.columns[table.column_count] = first->text;
        table.types[table.column_count] = declared_type(parser, definition, length);
        table.column_count++;
        bool integer_type = length > 1 && token_is(&definition[1], "INTEGER");
        if (integer_type) {
            integer_columns = arena_grow(&parser->arena, integer_columns, integer_count, &integer_capacity,
                                         sizeof *integer_columns);
            integer_columns[integer_count++] = first->text;
        }
        for (size_t i = 1; i + 1 < length; i++) {
            if (integer_type && token_is(&definition[i], "PRIMARY") && token_is(&definition[i + 1], "KEY")
                    && !(i + 2 < length && token_is(&definition[i + 2], "DESC"))) {
                table.rowid_alias = (int) table.column_count - 1;
            }
        }
    } while (accept(parser, ","));
    return table;
}

bool create_table_is_real(const CreateTable *table, size_t column) {
    const char *type = table->types[column];
    if (ascii_contains_ignore_case(type, "INT") || ascii_contains_ignore_case(type, "CHAR")
            || ascii_contains_ignore_case(type, "CLOB") || ascii_contains_ignore_case(type, "TEXT")
            || ascii_contains_ignore_case(type, "BLOB")) {
        return false;
    }
    return ascii_contains_ignore_case(type, "REAL") || ascii_contains_ignore_case(type, "FLOA")
           || ascii_contains_ignore_case(type, "DOUB");
}

/** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
static CreateIndex create_index(Parser *parser) {
    CreateIndex index = { 0 };
    size_t capacity = 0;
    expect(parser, "CREATE");
    accept(parser, "UNIQUE");
    expect(parser, "INDEX");
    skip_if_not_exists(parser);
    index.name = qualified_name(parser);
    expect(parser, "ON");
    index.table = name(parser);
    expect(parser, "(");
    do {
        index.columns = arena_grow(&parser->arena, index.columns, index.column_count, &capacity, sizeof *index.columns);
        index.columns[index.column_count++] = name(parser);
        if (accept(parser, "COLLATE")) {
            name(parser);
        }
        if (!accept(parser, "ASC")) {
            accept(parser, "DESC");
        }
    } while (accept(parser, ","));
    expect(parser, ")");
    index.partial = accept(parser, "WHERE");
    return index;
}

static Parser *new_parser(void) {
    Parser *parser = xmalloc(sizeof *parser);
    memset(parser, 0, sizeof *parser);
    return parser;
}

static bool give_up(Parser *parser, char *error) {
    snprintf(error, SQL_ERROR_SIZE, "%s", parser->error);
    arena_free(&parser->arena);
    free(parser);
    return false;
}

bool sql_parse_select(const char *sql, Select *select, char *error) {
    Parser *parser = new_parser();
    if (setjmp(parser->failed) != 0) {
        return give_up(parser, error);
    }
    tokenize(parser, sql);
    *select = select_statement(parser);
    finish(parser);
    select->arena = parser->arena;
    free(parser);
    return true;
}

bool sql_parse_create_table(const char *sql, CreateTable *table, char *error) {
    Parser *parser = new_parser();
    if (setjmp(parser->failed) != 0) {
        return give_up(parser, error);
    }
    tokenize(parser, sql);
    *table = create_table(parser);
    table->arena = parser->arena;
    free(parser);
    return true;
}

bool sql_parse_create_index(const char *sql, CreateIndex *index, char *error) {
    Parser *parser = new_parser();
    if (setjmp(parser->failed) != 0) {
        return give_up(parser, error);
    }
    tokenize(parser, sql);
    *index = create_index(parser);
    index->arena = parser->arena;
    free(parser);
    return true;
}

void select_free(Select *select) {
    arena_free(&select->arena);
    *select = (Select) { 0 };
}

void create_table_free(CreateTable *table) {
    arena_free(&table->arena);
    *table = (CreateTable) { 0 };
}

void create_index_free(CreateIndex *index) {
    arena_free(&index->arena);
    *index = (CreateIndex) { 0 };
}
