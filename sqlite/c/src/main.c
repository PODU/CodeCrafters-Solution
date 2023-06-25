#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "database.h"
#include "query.h"
#include "sql.h"
#include "util.h"

static bool is_table(const SchemaEntry *entry) {
    return entry->type != NULL && strcmp(entry->type, "table") == 0;
}

static void dbinfo(Database *database) {
    Schema schema = database_schema(database);
    size_t tables = 0;
    for (size_t i = 0; i < schema.count; i++) {
        tables += is_table(&schema.entries[i]);
    }
    printf("database page size: %u\n", database->page_size);
    printf("number of tables: %zu\n", tables);
    schema_free(&schema);
}

static int compare_names(const void *a, const void *b) {
    return strcmp(*(const char *const *) a, *(const char *const *) b);
}

/** Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables. */
static void tables(Database *database) {
    Schema schema = database_schema(database);
    const char **names = xmalloc(schema.count * sizeof *names);
    size_t count = 0;
    for (size_t i = 0; i < schema.count; i++) {
        const SchemaEntry *entry = &schema.entries[i];
        if (is_table(entry) && entry->name != NULL && !starts_with(entry->name, "sqlite_")) {
            names[count++] = entry->name;
        }
    }
    qsort(names, count, sizeof *names, compare_names);
    for (size_t i = 0; i < count; i++) {
        printf(i == 0 ? "%s" : " %s", names[i]);
    }
    printf("\n");
    free(names);
    schema_free(&schema);
}

/** A copy of text without leading and trailing whitespace, like Java's String.strip(). */
static char *strip(const char *text) {
    size_t length = strlen(text);
    while (length > 0 && (*text == ' ' || (*text >= '\t' && *text <= '\r'))) {
        text++, length--;
    }
    while (length > 0 && (text[length - 1] == ' ' || (text[length - 1] >= '\t' && text[length - 1] <= '\r'))) {
        length--;
    }
    return xstrndup(text, length);
}

/** ./your_program.sh <database path> <command> */
int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: ./your_program.sh <database path> <command>\n");
        return 1;
    }

    Database database;
    database_open(&database, argv[1]);
    char *command = strip(argv[2]);
    if (strcmp(command, ".dbinfo") == 0) {
        dbinfo(&database);
    } else if (strcmp(command, ".tables") == 0) {
        tables(&database);
    } else if (command[0] == '.') {
        fail("unknown command: %s", command);
    } else {
        Select select;
        char error[SQL_ERROR_SIZE];
        if (!sql_parse_select(command, &select, error)) {
            fail("%s", error);
        }
        // The rows are gathered first, so an error partway through prints none of them.
        Buffer out = { 0 };
        query_run(&database, &select, &out);
        fwrite(out.data, 1, out.length, stdout);
        buffer_free(&out);
        select_free(&select);
    }
    free(command);
    database_close(&database);
    return 0;
}
