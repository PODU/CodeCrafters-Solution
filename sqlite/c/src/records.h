/*
 * The record format, which is how SQLite stores a row: a header listing each
 * column's "serial type", then the column values back to back.
 * https://www.sqlite.org/fileformat.html#record_format
 */
#ifndef SQLITE_RECORDS_H
#define SQLITE_RECORDS_H

#include <stddef.h>

#include "values.h"

typedef enum {
    TEXT_UTF8 = 1,
    TEXT_UTF16LE = 2,
    TEXT_UTF16BE = 3,
} TextEncoding;

/**
 * Text and blob values point into the payload, so it has to outlive the
 * record. UTF-16 text is turned into UTF-8, which the record holds itself.
 */
typedef struct {
    Value *values;
    size_t count;
    unsigned char *text;
} Record;

Record record_decode(const unsigned char *payload, size_t size, TextEncoding encoding);

void record_free(Record *record);

#endif
