#pragma once

#include "values.hpp"

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

/**
 * A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
 * plus enough of CREATE TABLE and CREATE INDEX to read the schema. Mistakes in
 * the SQL throw std::invalid_argument.
 */
namespace sql {

struct Expr;
using ExprPtr = std::shared_ptr<const Expr>;

struct Column {
    std::string name;
};

struct Literal {
    Value value;
};

/** operator is one of OR, AND, =, !=, <, <=, >, >=. */
struct Binary {
    std::string op;
    ExprPtr left;
    ExprPtr right;
};

struct CountStar {};

struct Star {};

struct Expr {
    std::variant<Column, Literal, Binary, CountStar, Star> node;
};

struct Select {
    std::vector<ExprPtr> columns;
    std::string table;
    ExprPtr where; // null if there's no WHERE
    std::optional<std::int64_t> limit;
};

/**
 * The columns of a table, in the order they're stored, with their declared
 * types ("" if none). rowid_alias is the INTEGER PRIMARY KEY column, or -1.
 * That column is stored as NULL, because its real value is the rowid.
 */
struct CreateTable {
    std::string name;
    std::vector<std::string> columns;
    std::vector<std::string> types;
    int rowid_alias = -1;

    /**
     * SQLite stores a whole-number REAL as an integer to save space, and
     * turns it back into a REAL when reading. A column has REAL affinity
     * when its type mentions REAL, FLOA or DOUB, and not INT.
     * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
     */
    bool is_real(std::size_t column) const;
};

/** partial means the index has a WHERE clause of its own, so it only covers some rows. */
struct CreateIndex {
    std::string name;
    std::string table;
    std::vector<std::string> columns;
    bool partial = false;
};

Select parse_select(std::string_view text);
CreateTable parse_create_table(std::string_view text);
CreateIndex parse_create_index(std::string_view text);

/** Keywords and names are case-insensitive, but only for ASCII letters, as in SQLite. */
bool same_name(std::string_view a, std::string_view b);

} // namespace sql
