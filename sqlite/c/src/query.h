/*
 * Runs a SELECT against one table, using an index when the WHERE clause allows it.
 */
#ifndef SQLITE_QUERY_H
#define SQLITE_QUERY_H

#include "database.h"
#include "sql.h"
#include "util.h"

/**
 * Appends the result rows to out. Mistakes in the query itself, like a table
 * that doesn't exist, fail with an error, and nothing gets printed.
 */
void query_run(Database *database, const Select *select, Buffer *out);

#endif
