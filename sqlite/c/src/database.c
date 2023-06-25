#include "database.h"

#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

#include "btree.h"
#include "util.h"

static const char MAGIC[16] = "SQLite format 3"; // the 16th byte is the zero on the end

void database_open(Database *database, const char *path) {
    *database = (Database) { 0 };
    database->file = fopen(path, "rb");
    if (database->file == NULL) {
        fail("%s: %s", path, strerror(errno));
    }
    unsigned char header[100];
    if (fread(header, 1, sizeof header, database->file) != sizeof header
            || memcmp(header, MAGIC, sizeof MAGIC) != 0) {
        fail("file is not a database");
    }
    Cursor cursor = cursor_at(header, sizeof header, 16);
    unsigned size = cursor_u16(&cursor);
    database->page_size = size == 1 ? 65536 : size; // 65536 doesn't fit in two bytes, so it's stored as 1
    database->usable_size = database->page_size - header[20];
    cursor = cursor_at(header, sizeof header, 56);
    switch (cursor_u32(&cursor)) {
    case 2:
        database->text_encoding = TEXT_UTF16LE;
        break;
    case 3:
        database->text_encoding = TEXT_UTF16BE;
        break;
    default:
        database->text_encoding = TEXT_UTF8;
        break;
    }
}

static Page *read_page(Database *database, uint32_t number) {
    Page *page = xmalloc(sizeof *page);
    *page = (Page) { .number = number, .data = xmalloc(database->page_size), .size = database->page_size };
    // fseek takes a long, which is 64 bits on Linux, so any page in a real file fits.
    long long start = (long long) (number - 1) * database->page_size;
    if (start > LONG_MAX || fseek(database->file, (long) start, SEEK_SET) != 0
            || fread(page->data, 1, page->size, database->file) != page->size) {
        fail("page %u is past the end of the file", number);
    }
    return page;
}

Page *database_page(Database *database, uint32_t number) {
    if (number == 0) {
        fail("page 0 is past the end of the file"); // page numbers start at 1, so 0 is never a real page
    }
    database->clock++;
    size_t oldest = 0;
    for (size_t i = 0; i < DATABASE_CACHE_SIZE; i++) {
        Page *cached = database->cache[i];
        if (cached != NULL && cached->number == number) {
            database->last_used[i] = database->clock;
            cached->references++;
            return cached;
        }
        if (cached == NULL || (database->cache[oldest] != NULL && database->last_used[i] < database->last_used[oldest])) {
            oldest = i;
        }
    }

    Page *page = read_page(database, number);
    if (database->cache[oldest] != NULL) {
        page_release(database->cache[oldest]); // whoever is still reading it keeps it alive
    }
    database->cache[oldest] = page;
    database->last_used[oldest] = database->clock;
    page->references = 2; // one for the cache, one for the caller
    return page;
}

static char *text_or_null(const Record *row, size_t column) {
    if (column >= row->count || row->values[column].type != VALUE_TEXT) {
        return NULL;
    }
    return xstrndup((const char *) row->values[column].bytes, row->values[column].length);
}

typedef struct {
    Schema *schema;
    size_t capacity;
    TextEncoding encoding;
} SchemaBuilder;

static void add_entry(int64_t rowid, const unsigned char *payload, size_t size, void *context) {
    (void) rowid;
    SchemaBuilder *builder = context;
    Schema *schema = builder->schema;
    Record row = record_decode(payload, size, builder->encoding);
    SchemaEntry entry = {
        .type = text_or_null(&row, 0),
        .name = text_or_null(&row, 1),
        .table_name = text_or_null(&row, 2),
        .root_page = row.count > 3 && row.values[3].type == VALUE_INTEGER ? (uint32_t) row.values[3].integer : 0,
        .sql = text_or_null(&row, 4),
    };
    record_free(&row);
    schema->entries = grow(schema->entries, schema->count, &builder->capacity, sizeof *schema->entries);
    schema->entries[schema->count++] = entry;
}

Schema database_schema(Database *database) {
    Schema schema = { 0 };
    SchemaBuilder builder = { .schema = &schema, .encoding = database->text_encoding };
    btree_scan_table(database, 1, add_entry, &builder);
    return schema;
}

void schema_free(Schema *schema) {
    for (size_t i = 0; i < schema->count; i++) {
        SchemaEntry *entry = &schema->entries[i];
        free(entry->type);
        free(entry->name);
        free(entry->table_name);
        free(entry->sql);
    }
    free(schema->entries);
    *schema = (Schema) { 0 };
}

void database_close(Database *database) {
    for (size_t i = 0; i < DATABASE_CACHE_SIZE; i++) {
        if (database->cache[i] != NULL) {
            page_release(database->cache[i]);
        }
    }
    fclose(database->file);
    *database = (Database) { 0 };
}
