#pragma once

#include "btree.hpp"
#include "database.hpp"
#include "sql.hpp"

#include <ostream>
#include <stdexcept>
#include <vector>

/** Thrown for mistakes in the query itself, like a table that doesn't exist. */
class QueryError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

/** Runs a SELECT against one table, using an index when the WHERE clause allows it. */
class Query {
public:
    explicit Query(Database& database) : database_(database), btree_(database) {}

    void run(const sql::Select& select, std::ostream& out);

private:
    void for_each_candidate(const std::vector<Database::SchemaEntry>& schema, const Database::SchemaEntry& table,
                            const sql::ExprPtr& where, const BTree::RowVisitor& visitor);

    Database& database_;
    BTree btree_;
};
