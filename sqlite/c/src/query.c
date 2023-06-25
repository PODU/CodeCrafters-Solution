#include "query.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "btree.h"
#include "records.h"

/** One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid. */
typedef struct {
    int64_t rowid;
    const Record *record;
    const CreateTable *definition;
} Row;

static int column_index(const CreateTable *definition, const char *name) {
    for (size_t i = 0; i < definition->column_count; i++) {
        if (ascii_equals_ignore_case(definition->columns[i], name)) {
            return (int) i;
        }
    }
    return -1;
}

static bool is_rowid_name(const char *name) {
    return ascii_equals_ignore_case(name, "rowid") || ascii_equals_ignore_case(name, "oid")
           || ascii_equals_ignore_case(name, "_rowid_");
}

static Value row_get(const Row *row, const char *name) {
    int index = column_index(row->definition, name);
    if (index < 0 || index == row->definition->rowid_alias) {
        return value_integer(row->rowid); // check_columns already made sure a missing name is rowid, oid or _rowid_
    }
    // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
    Value value = (size_t) index < row->record->count ? row->record->values[index] : value_null();
    if (value.type == VALUE_INTEGER && create_table_is_real(row->definition, (size_t) index)) {
        return value_real((double) value.integer);
    }
    return value;
}

static bool is_true(const Value *value) {
    Value number;
    switch (value->type) {
    case VALUE_INTEGER:
        return value->integer != 0;
    case VALUE_REAL:
        return value->real != 0;
    case VALUE_TEXT:
        return value_parse_number(value->bytes, value->length, &number) && is_true(&number);
    default:
        return false;
    }
}

static Value compare(Operator operator, const Value *a, const Value *b) {
    if (a->type == VALUE_NULL || b->type == VALUE_NULL) {
        return value_null(); // anything compared with NULL is unknown
    }
    int comparison = value_compare_loosely(a, b);
    bool result;
    switch (operator) {
    case OP_EQUAL:
        result = comparison == 0;
        break;
    case OP_NOT_EQUAL:
        result = comparison != 0;
        break;
    case OP_LESS:
        result = comparison < 0;
        break;
    case OP_LESS_EQUAL:
        result = comparison <= 0;
        break;
    case OP_GREATER:
        result = comparison > 0;
        break;
    default:
        result = comparison >= 0;
        break;
    }
    return value_integer(result ? 1 : 0);
}

/** Booleans come out as 1, 0 or NULL (unknown), as in SQL. */
static Value evaluate(const Expr *expr, const Row *row) {
    switch (expr->kind) {
    case EXPR_COLUMN:
        return row_get(row, expr->name);
    case EXPR_LITERAL:
        return expr->value;
    case EXPR_BINARY:
        break;
    default:
        fail("can't evaluate COUNT(*) or * per row");
    }

    Value a = evaluate(expr->left, row);
    if (expr->operator == OP_AND) {
        if (a.type != VALUE_NULL && !is_true(&a)) {
            return value_integer(0);
        }
        Value b = evaluate(expr->right, row);
        if (b.type != VALUE_NULL && !is_true(&b)) {
            return value_integer(0);
        }
        return a.type == VALUE_NULL || b.type == VALUE_NULL ? value_null() : value_integer(1);
    }
    if (expr->operator == OP_OR) {
        if (is_true(&a)) {
            return value_integer(1);
        }
        Value b = evaluate(expr->right, row);
        if (is_true(&b)) {
            return value_integer(1);
        }
        return a.type == VALUE_NULL || b.type == VALUE_NULL ? value_null() : value_integer(0);
    }
    Value b = evaluate(expr->right, row);
    return compare(expr->operator, &a, &b);
}

static void check_columns(const Expr *expr, const CreateTable *definition) {
    if (expr->kind == EXPR_COLUMN) {
        if (column_index(definition, expr->name) < 0 && !is_rowid_name(expr->name)) {
            fail("no such column: %s", expr->name);
        }
    } else if (expr->kind == EXPR_BINARY) {
        check_columns(expr->left, definition);
        check_columns(expr->right, definition);
    }
}

/** The result columns, with * turned into every column of the table. They live in the arena. */
static const Expr **expand_star(const Select *select, const CreateTable *definition, Arena *arena, size_t *count) {
    const Expr **expanded = NULL;
    size_t capacity = 0;
    *count = 0;
    for (size_t i = 0; i < select->column_count; i++) {
        const Expr *column = select->columns[i];
        if (column->kind != EXPR_STAR) {
            expanded = arena_grow(arena, expanded, *count, &capacity, sizeof *expanded);
            expanded[(*count)++] = column;
            continue;
        }
        for (size_t c = 0; c < definition->column_count; c++) {
            Expr *named = arena_alloc(arena, sizeof *named);
            *named = (Expr) { .kind = EXPR_COLUMN, .name = definition->columns[c] };
            expanded = arena_grow(arena, expanded, *count, &capacity, sizeof *expanded);
            expanded[(*count)++] = named;
        }
    }
    return expanded;
}

/**
 * If every matching row must have column = some literal, returns that literal.
 * That holds for "column = literal" on its own, or as one side of an AND.
 */
static const Value *equality_key(const Expr *where, const char *column) {
    if (where == NULL || where->kind != EXPR_BINARY) {
        return NULL;
    }
    if (where->operator == OP_AND) {
        const Value *key = equality_key(where->left, column);
        return key != NULL ? key : equality_key(where->right, column);
    }
    if (where->operator != OP_EQUAL) {
        return NULL;
    }
    // Text keys only: the index stores numbers and text differently, and a
    // numeric literal against a text column would need type conversions.
    const Expr *left = where->left, *right = where->right;
    if (left->kind == EXPR_COLUMN && ascii_equals_ignore_case(left->name, column)
            && right->kind == EXPR_LITERAL && right->value.type == VALUE_TEXT) {
        return &right->value;
    }
    if (right->kind == EXPR_COLUMN && ascii_equals_ignore_case(right->name, column)
            && left->kind == EXPR_LITERAL && left->value.type == VALUE_TEXT) {
        return &left->value;
    }
    return NULL;
}

/** An index with no SQL is SQLite's own, for a UNIQUE constraint. */
static bool is_usable_index(const SchemaEntry *entry, const SchemaEntry *table) {
    return entry->type != NULL && strcmp(entry->type, "index") == 0 && entry->sql != NULL
           && entry->table_name != NULL && ascii_equals_ignore_case(entry->table_name, table->table_name);
}

/**
 * Visits the rows that might match. With an index on a column the WHERE
 * clause pins to one value, that's only the rows the index points at.
 * Otherwise it's every row in the table.
 */
static void for_each_candidate(Database *database, const Schema *schema, const SchemaEntry *table,
                               const Expr *where, RowVisitor visitor, void *context) {
    for (size_t i = 0; i < schema->count; i++) {
        const SchemaEntry *entry = &schema->entries[i];
        if (!is_usable_index(entry, table)) {
            continue;
        }
        CreateIndex index;
        char error[SQL_ERROR_SIZE];
        if (!sql_parse_create_index(entry->sql, &index, error)) {
            continue; // an index on an expression, which the parser doesn't follow
        }
        const Value *key = index.partial ? NULL : equality_key(where, index.columns[0]);
        if (key == NULL) {
            create_index_free(&index);
            continue;
        }
        RowidList rowids = { 0 };
        btree_search_index(database, entry->root_page, key, &rowids);
        create_index_free(&index);
        for (size_t r = 0; r < rowids.count; r++) {
            size_t size;
            unsigned char *payload = btree_find_row(database, table->root_page, rowids.items[r], &size);
            if (payload != NULL) {
                visitor(rowids.items[r], payload, size, context);
                free(payload);
            }
        }
        free(rowids.items);
        return;
    }
    btree_scan_table(database, table->root_page, visitor, context);
}

typedef struct {
    const Select *select;
    const CreateTable *definition;
    const Expr **columns;
    size_t column_count;
    bool counting;
    TextEncoding encoding;
    int64_t count;
    Buffer *out;
} Run;

static void visit_row(int64_t rowid, const unsigned char *payload, size_t size, void *context) {
    Run *run = context;
    if (run->select->has_limit && run->count >= run->select->limit) {
        return;
    }
    Record record = record_decode(payload, size, run->encoding);
    Row row = { .rowid = rowid, .record = &record, .definition = run->definition };
    if (run->select->where != NULL) {
        Value matched = evaluate(run->select->where, &row);
        if (!is_true(&matched)) {
            record_free(&record);
            return;
        }
    }
    run->count++;
    if (!run->counting) {
        for (size_t i = 0; i < run->column_count; i++) {
            if (i > 0) {
                buffer_append_byte(run->out, '|');
            }
            Value value = evaluate(run->columns[i], &row);
            value_format(&value, run->out);
        }
        buffer_append_byte(run->out, '\n');
    }
    record_free(&record);
}

void query_run(Database *database, const Select *select, Buffer *out) {
    Schema schema = database_schema(database);
    const SchemaEntry *table = NULL;
    for (size_t i = 0; i < schema.count && table == NULL; i++) {
        const SchemaEntry *entry = &schema.entries[i];
        if (entry->type != NULL && strcmp(entry->type, "table") == 0 && entry->table_name != NULL
                && ascii_equals_ignore_case(entry->table_name, select->table)) {
            table = entry;
        }
    }
    if (table == NULL) {
        fail("no such table: %s", select->table);
    }
    CreateTable definition;
    char error[SQL_ERROR_SIZE];
    if (table->sql == NULL || !sql_parse_create_table(table->sql, &definition, error)) {
        fail("%s", table->sql == NULL ? "table has no SQL" : error);
    }

    Arena arena = { 0 };
    size_t column_count;
    const Expr **columns = expand_star(select, &definition, &arena, &column_count);
    for (size_t i = 0; i < column_count; i++) {
        check_columns(columns[i], &definition);
    }
    if (select->where != NULL) {
        check_columns(select->where, &definition);
    }

    // COUNT(*) on its own: no need to look at the rows themselves.
    bool counting = false;
    for (size_t i = 0; i < column_count; i++) {
        counting = counting || columns[i]->kind == EXPR_COUNT_STAR;
    }
    if (counting && column_count > 1) {
        fail("COUNT(*) can't be mixed with other columns here");
    }
    char text[32];
    if (counting && select->where == NULL) {
        snprintf(text, sizeof text, "%" PRId64 "\n", btree_count_rows(database, table->root_page));
        buffer_append_string(out, text);
    } else {
        Run run = {
            .select = select,
            .definition = &definition,
            .columns = columns,
            .column_count = column_count,
            .counting = counting,
            .encoding = database->text_encoding,
            .out = out,
        };
        for_each_candidate(database, &schema, table, select->where, visit_row, &run);
        if (counting) {
            snprintf(text, sizeof text, "%" PRId64 "\n", run.count);
            buffer_append_string(out, text);
        }
    }

    arena_free(&arena);
    create_table_free(&definition);
    schema_free(&schema);
}
