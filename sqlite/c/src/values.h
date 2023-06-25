/*
 * Column values, and comparing and printing them.
 */
#ifndef SQLITE_VALUES_H
#define SQLITE_VALUES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "util.h"

typedef enum {
    VALUE_NULL,
    VALUE_INTEGER,
    VALUE_REAL,
    VALUE_TEXT,
    VALUE_BLOB,
} ValueType;

/**
 * Text is UTF-8, and neither text nor blobs end in a zero byte. A value
 * doesn't own its bytes: they belong to the record or statement it came from.
 */
typedef struct {
    ValueType type;
    int64_t integer;
    double real;
    const unsigned char *bytes;
    size_t length;
} Value;

Value value_null(void);
Value value_integer(int64_t integer);
Value value_real(double real);
Value value_text(const char *text, size_t length);

/**
 * SQLite's sort order: NULL, then numbers, then text, then blobs. Text
 * compares byte by byte as UTF-8, which is the default BINARY collation.
 */
int value_compare(const Value *a, const Value *b);

/**
 * Comparison for WHERE. Like SQLite comparing a text column with a number,
 * text that looks like a number is compared as one.
 */
int value_compare_loosely(const Value *a, const Value *b);

/**
 * Reads text as a number the way Java's Long.parseLong, then Double.parseDouble,
 * would, after trimming whitespace. Returns false if it isn't one.
 */
bool value_parse_number(const unsigned char *text, size_t length, Value *number);

/** Appends the value the way the sqlite3 shell prints it: NULL as nothing at all. */
void value_format(const Value *value, Buffer *out);

#endif
