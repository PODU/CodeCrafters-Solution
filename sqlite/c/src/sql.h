/*
 * A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
 * plus enough of CREATE TABLE and CREATE INDEX to read the schema.
 */
#ifndef SQLITE_SQL_H
#define SQLITE_SQL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "util.h"
#include "values.h"

/** Room for a parse error, which quotes the text it stopped at. */
#define SQL_ERROR_SIZE 512

typedef enum {
    EXPR_COLUMN,
    EXPR_LITERAL,
    EXPR_BINARY,
    EXPR_COUNT_STAR,
    EXPR_STAR,
} ExprKind;

/** "==" is parsed as OP_EQUAL, and "<>" as OP_NOT_EQUAL. */
typedef enum {
    OP_OR,
    OP_AND,
    OP_EQUAL,
    OP_NOT_EQUAL,
    OP_LESS,
    OP_LESS_EQUAL,
    OP_GREATER,
    OP_GREATER_EQUAL,
} Operator;

/** name is set for EXPR_COLUMN, value for EXPR_LITERAL, and the rest for EXPR_BINARY. */
typedef struct Expr {
    ExprKind kind;
    const char *name;
    Value value;
    Operator operator;
    struct Expr *left;
    struct Expr *right;
} Expr;

/** Everything a parsed statement points to lives in its arena, freed with its *_free function. */
typedef struct {
    Expr **columns;
    size_t column_count;
    const char *table;
    Expr *where;
    bool has_limit;
    int64_t limit;
    Arena arena;
} Select;

/**
 * The columns of a table, in the order they're stored, with their declared
 * types ("" if none). rowid_alias is the INTEGER PRIMARY KEY column, or -1.
 * That column is stored as NULL, because its real value is the rowid.
 */
typedef struct {
    const char *name;
    const char **columns;
    const char **types;
    size_t column_count;
    int rowid_alias;
    Arena arena;
} CreateTable;

/** partial means the index has a WHERE clause of its own, so it only covers some rows. */
typedef struct {
    const char *name;
    const char *table;
    const char **columns;
    size_t column_count;
    bool partial;
    Arena arena;
} CreateIndex;

/** Each returns false, with the reason in error[0..SQL_ERROR_SIZE), if the SQL can't be parsed. */
bool sql_parse_select(const char *sql, Select *select, char *error);
bool sql_parse_create_table(const char *sql, CreateTable *table, char *error);
bool sql_parse_create_index(const char *sql, CreateIndex *index, char *error);

/**
 * SQLite stores a whole-number REAL as an integer to save space, and
 * turns it back into a REAL when reading. A column has REAL affinity
 * when its type mentions REAL, FLOA or DOUB, and not INT.
 * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
 */
bool create_table_is_real(const CreateTable *table, size_t column);

void select_free(Select *select);
void create_table_free(CreateTable *table);
void create_index_free(CreateIndex *index);

#endif
