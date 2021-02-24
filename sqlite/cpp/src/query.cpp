#include "query.hpp"

#include "records.hpp"

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>
#include <string>

namespace {

bool is_rowid_name(std::string_view name) {
    return sql::same_name(name, "rowid") || sql::same_name(name, "oid") || sql::same_name(name, "_rowid_");
}

int index_of(const sql::CreateTable& definition, std::string_view name) {
    for (std::size_t i = 0; i < definition.columns.size(); ++i) {
        if (sql::same_name(definition.columns[i], name)) {
            return static_cast<int>(i);
        }
    }
    return -1;
}

/** One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid. */
struct Row {
    std::int64_t rowid;
    std::vector<Value> values;
    const sql::CreateTable& definition;

    Value get(std::string_view name) const {
        int index = index_of(definition, name);
        if (index < 0) {
            return rowid; // check_columns already made sure this is rowid, oid or _rowid_
        }
        if (index == definition.rowid_alias) {
            return rowid;
        }
        // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        auto position = static_cast<std::size_t>(index);
        Value value = position < values.size() ? values[position] : Value{};
        if (const auto* whole = std::get_if<std::int64_t>(&value); whole != nullptr && definition.is_real(position)) {
            return static_cast<double>(*whole);
        }
        return value;
    }
};

/**
 * If every matching row must have column = some literal, returns that literal.
 * That holds for "column = literal" on its own, or as one side of an AND.
 */
std::optional<std::string> equality_key(const sql::ExprPtr& where, std::string_view column) {
    const auto* binary = where == nullptr ? nullptr : std::get_if<sql::Binary>(&where->node);
    if (binary == nullptr) {
        return std::nullopt;
    }
    if (binary->op == "AND") {
        auto key = equality_key(binary->left, column);
        return key ? key : equality_key(binary->right, column);
    }
    if (binary->op != "=") {
        return std::nullopt;
    }
    // Text keys only: the index stores numbers and text differently, and a
    // numeric literal against a text column would need type conversions.
    auto match = [&](const sql::ExprPtr& side, const sql::ExprPtr& other) -> std::optional<std::string> {
        const auto* name = std::get_if<sql::Column>(&side->node);
        const auto* literal = std::get_if<sql::Literal>(&other->node);
        if (name != nullptr && sql::same_name(name->name, column) && literal != nullptr) {
            if (const auto* text = std::get_if<std::string>(&literal->value)) {
                return *text;
            }
        }
        return std::nullopt;
    };
    auto key = match(binary->left, binary->right);
    return key ? key : match(binary->right, binary->left);
}

std::vector<sql::ExprPtr> expand_star(const std::vector<sql::ExprPtr>& columns, const sql::CreateTable& definition) {
    std::vector<sql::ExprPtr> expanded;
    for (const sql::ExprPtr& column : columns) {
        if (std::holds_alternative<sql::Star>(column->node)) {
            for (const std::string& name : definition.columns) {
                expanded.push_back(std::make_shared<const sql::Expr>(sql::Expr{sql::Column{name}}));
            }
        } else {
            expanded.push_back(column);
        }
    }
    return expanded;
}

void check_columns(const sql::Expr& expr, const sql::CreateTable& definition) {
    if (const auto* column = std::get_if<sql::Column>(&expr.node)) {
        if (index_of(definition, column->name) < 0 && !is_rowid_name(column->name)) {
            throw QueryError("no such column: " + column->name);
        }
    } else if (const auto* binary = std::get_if<sql::Binary>(&expr.node)) {
        check_columns(*binary->left, definition);
        check_columns(*binary->right, definition);
    }
}

bool is_true(const Value& value) {
    if (const auto* whole = std::get_if<std::int64_t>(&value)) {
        return *whole != 0;
    }
    if (const auto* real = std::get_if<double>(&value)) {
        return *real != 0;
    }
    if (const auto* text = std::get_if<std::string>(&value)) {
        std::string_view stripped(*text);
        auto start = stripped.find_first_not_of(" \t\n\v\f\r");
        stripped = start == std::string_view::npos ? std::string_view{} : stripped.substr(start);
        stripped = stripped.substr(0, stripped.find_last_not_of(" \t\n\v\f\r") + 1);
        auto number = values::parse_real(stripped);
        return number && *number != 0;
    }
    return false;
}

Value compare(const std::string& op, const Value& a, const Value& b) {
    if (std::holds_alternative<std::monostate>(a) || std::holds_alternative<std::monostate>(b)) {
        return std::monostate{}; // anything compared with NULL is unknown
    }
    int comparison = values::compare_loosely(a, b);
    bool result = op == "="    ? comparison == 0
                  : op == "!=" ? comparison != 0
                  : op == "<"  ? comparison < 0
                  : op == "<=" ? comparison <= 0
                  : op == ">"  ? comparison > 0
                  : op == ">=" ? comparison >= 0
                               : throw std::logic_error("unknown operator " + op);
    return std::int64_t{result ? 1 : 0};
}

/** Booleans come out as 1, 0 or NULL (unknown), as in SQL. */
Value evaluate(const sql::Expr& expr, const Row& row) {
    if (const auto* column = std::get_if<sql::Column>(&expr.node)) {
        return row.get(column->name);
    }
    if (const auto* literal = std::get_if<sql::Literal>(&expr.node)) {
        return literal->value;
    }
    const auto* binary = std::get_if<sql::Binary>(&expr.node);
    if (binary == nullptr) {
        throw std::logic_error("can't evaluate * or COUNT(*) per row");
    }
    auto is_null = [](const Value& value) { return std::holds_alternative<std::monostate>(value); };
    if (binary->op == "AND") {
        Value a = evaluate(*binary->left, row);
        if (!is_null(a) && !is_true(a)) {
            return std::int64_t{0};
        }
        Value b = evaluate(*binary->right, row);
        if (!is_null(b) && !is_true(b)) {
            return std::int64_t{0};
        }
        return is_null(a) || is_null(b) ? Value{} : Value{std::int64_t{1}};
    }
    if (binary->op == "OR") {
        Value a = evaluate(*binary->left, row);
        if (is_true(a)) {
            return std::int64_t{1};
        }
        Value b = evaluate(*binary->right, row);
        if (is_true(b)) {
            return std::int64_t{1};
        }
        return is_null(a) || is_null(b) ? Value{} : Value{std::int64_t{0}};
    }
    return compare(binary->op, evaluate(*binary->left, row), evaluate(*binary->right, row));
}

} // namespace

void Query::run(const sql::Select& select, std::ostream& out) {
    std::vector<Database::SchemaEntry> schema = database_.schema();
    auto table = std::ranges::find_if(schema, [&](const Database::SchemaEntry& entry) {
        return entry.type == "table" && sql::same_name(entry.table_name, select.table);
    });
    if (table == schema.end()) {
        throw QueryError("no such table: " + select.table);
    }
    sql::CreateTable definition = sql::parse_create_table(table->sql.value_or(""));

    std::vector<sql::ExprPtr> columns = expand_star(select.columns, definition);
    for (const sql::ExprPtr& column : columns) {
        check_columns(*column, definition);
    }
    if (select.where != nullptr) {
        check_columns(*select.where, definition);
    }

    // COUNT(*) on its own: no need to look at the rows themselves.
    bool counting = std::ranges::any_of(
        columns, [](const sql::ExprPtr& column) { return std::holds_alternative<sql::CountStar>(column->node); });
    if (counting && columns.size() > 1) {
        throw QueryError("COUNT(*) can't be mixed with other columns here");
    }
    if (counting && select.where == nullptr) {
        out << btree_.count_rows(table->root_page) << '\n';
        return;
    }

    std::int64_t count = 0;
    std::int64_t limit = select.limit.value_or(std::numeric_limits<std::int64_t>::max());
    std::string output;
    for_each_candidate(schema, *table, select.where, [&](std::int64_t rowid, std::span<const std::uint8_t> payload) {
        if (count >= limit) {
            return;
        }
        Row row{rowid, records::decode(payload, database_.text_encoding()), definition};
        if (select.where != nullptr && !is_true(evaluate(*select.where, row))) {
            return;
        }
        ++count;
        if (!counting) {
            for (std::size_t i = 0; i < columns.size(); ++i) {
                output += (i == 0 ? "" : "|") + values::format(evaluate(*columns[i], row));
            }
            output += '\n';
        }
    });
    if (counting) {
        out << count << '\n';
    } else {
        out << output;
    }
}

/**
 * Visits the rows that might match. With an index on a column the WHERE
 * clause pins to one value, that's only the rows the index points at.
 * Otherwise it's every row in the table.
 */
void Query::for_each_candidate(const std::vector<Database::SchemaEntry>& schema, const Database::SchemaEntry& table,
                               const sql::ExprPtr& where, const BTree::RowVisitor& visitor) {
    for (const Database::SchemaEntry& entry : schema) {
        if (entry.type != "index" || !entry.sql || !sql::same_name(entry.table_name, table.table_name)) {
            continue; // indexes without SQL are SQLite's own, for UNIQUE constraints
        }
        sql::CreateIndex index;
        try {
            index = sql::parse_create_index(*entry.sql);
        } catch (const std::invalid_argument&) {
            continue; // an index on an expression, which the parser doesn't follow
        }
        auto key = index.partial ? std::nullopt : equality_key(where, index.columns.front());
        if (!key) {
            continue;
        }
        std::vector<std::int64_t> rowids;
        btree_.search_index(entry.root_page, Value{*key}, [&](std::int64_t rowid) { rowids.push_back(rowid); });
        for (std::int64_t rowid : rowids) {
            if (auto payload = btree_.find_row(table.root_page, rowid)) {
                visitor(rowid, *payload);
            }
        }
        return;
    }
    btree_.scan_table(table.root_page, visitor);
}
