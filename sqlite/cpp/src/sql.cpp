#include "sql.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <stdexcept>
#include <utility>

namespace {

// Bytes from 0x80 up are parts of UTF-8 characters, which count as letters in names.
bool is_letter(char c) {
    return std::isalpha(static_cast<unsigned char>(c)) || static_cast<unsigned char>(c) >= 0x80;
}

bool is_digit(char c) {
    return std::isdigit(static_cast<unsigned char>(c));
}

bool is_space(char c) {
    return std::isspace(static_cast<unsigned char>(c));
}

std::string upper(std::string_view text) {
    std::string out(text);
    for (char& c : out) {
        c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
    }
    return out;
}

enum class Kind { word, quoted, string, number, symbol, end };

std::string_view kind_name(Kind kind) {
    switch (kind) {
    case Kind::word:
        return "word";
    case Kind::quoted:
        return "quoted";
    case Kind::string:
        return "string";
    case Kind::number:
        return "number";
    case Kind::symbol:
        return "symbol";
    default:
        return "end";
    }
}

/** word is a keyword or a bare name, quoted a name in "", `` or [] quotes. */
struct Token {
    Kind kind;
    std::string text;

    bool is(std::string_view keyword) const {
        return (kind == Kind::word || kind == Kind::symbol) && sql::same_name(text, keyword);
    }

    bool is_name() const {
        return kind == Kind::word || kind == Kind::quoted;
    }
};

std::vector<Token> tokenize(std::string_view sql) {
    std::vector<Token> tokens;
    std::size_t i = 0;
    while (i < sql.size()) {
        char c = sql[i];
        if (is_space(c)) {
            ++i;
        } else if (sql.substr(i).starts_with("--")) {
            auto end = sql.find('\n', i);
            i = end == std::string_view::npos ? sql.size() : end;
        } else if (c == '\'' || c == '"' || c == '`' || c == '[') {
            char close = c == '[' ? ']' : c;
            std::string text;
            ++i;
            while (true) {
                if (i >= sql.size()) {
                    throw std::invalid_argument("unterminated " + std::string(1, c) + " in: " + std::string(sql));
                }
                char d = sql[i++];
                if (d == close) {
                    // A doubled quote stands for one quote character.
                    if (close != ']' && i < sql.size() && sql[i] == close) {
                        text += close;
                        ++i;
                        continue;
                    }
                    break;
                }
                text += d;
            }
            tokens.push_back({c == '\'' ? Kind::string : Kind::quoted, std::move(text)});
        } else if (is_digit(c) || (c == '.' && i + 1 < sql.size() && is_digit(sql[i + 1]))) {
            std::size_t start = i;
            while (i < sql.size() && (is_letter(sql[i]) || is_digit(sql[i]) || sql[i] == '.')) {
                ++i;
            }
            tokens.push_back({Kind::number, std::string(sql.substr(start, i - start))});
        } else if (is_letter(c) || c == '_') {
            std::size_t start = i;
            while (i < sql.size() && (is_letter(sql[i]) || is_digit(sql[i]) || sql[i] == '_' || sql[i] == '$')) {
                ++i;
            }
            tokens.push_back({Kind::word, std::string(sql.substr(start, i - start))});
        } else {
            constexpr std::array<std::string_view, 5> pairs{"<=", ">=", "<>", "!=", "=="};
            std::string_view two = sql.substr(i, 2);
            if (std::ranges::find(pairs, two) != pairs.end()) {
                tokens.push_back({Kind::symbol, std::string(two)});
                i += 2;
            } else {
                tokens.push_back({Kind::symbol, std::string(1, c)});
                ++i;
            }
        }
    }
    tokens.push_back({Kind::end, ""});
    return tokens;
}

template <typename Node>
sql::ExprPtr make(Node node) {
    return std::make_shared<const sql::Expr>(sql::Expr{std::move(node)});
}

/** Numbers that don't fit in 64 bits become reals, as in SQLite. */
Value number(const std::string& text) {
    if (auto whole = values::parse_integer(text)) {
        return *whole;
    }
    if (auto real = values::parse_real(text)) {
        return *real;
    }
    throw std::invalid_argument("For input string: \"" + text + "\"");
}

Value negate(const Value& number) {
    if (const auto* whole = std::get_if<std::int64_t>(&number)) {
        return -*whole;
    }
    return -std::get<double>(number);
}

constexpr std::array<std::string_view, 11> column_constraints{
    "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT", "COLLATE", "REFERENCES", "GENERATED", "AS"};

/** The words after a column's name and before its first constraint, like "VARCHAR ( 20 )". */
std::string declared_type(const std::vector<Token>& definition) {
    std::string type;
    for (std::size_t i = 1; i < definition.size(); ++i) {
        const Token& token = definition[i];
        if (std::ranges::any_of(column_constraints, [&](std::string_view word) { return token.is(word); })) {
            break;
        }
        type += (type.empty() ? "" : " ") + token.text;
    }
    return type;
}

class Parser {
public:
    explicit Parser(std::string_view sql) : tokens_(tokenize(sql)) {}

    sql::Select select() {
        expect("SELECT");
        std::vector<sql::ExprPtr> columns;
        do {
            columns.push_back(result_column());
        } while (accept(","));
        expect("FROM");
        std::string table = name();

        sql::ExprPtr where;
        if (accept("WHERE")) {
            where = expression();
        }
        std::optional<std::int64_t> limit;
        if (accept("LIMIT")) {
            std::string text = expect_kind(Kind::number).text;
            limit = values::parse_integer(text);
            if (!limit) {
                throw std::invalid_argument("For input string: \"" + text + "\"");
            }
        }
        return {std::move(columns), std::move(table), std::move(where), limit};
    }

    /**
     * CREATE TABLE name (column type constraints..., table constraints...)
     * Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
     */
    sql::CreateTable create_table() {
        expect("CREATE");
        if (!accept("TEMP")) {
            accept("TEMPORARY");
        }
        expect("TABLE");
        skip_if_not_exists();
        sql::CreateTable table;
        table.name = qualified_name();
        expect("(");

        std::vector<std::string> integer_columns;
        do {
            std::vector<Token> definition = definition_tokens();
            const Token& first = definition.front();
            if (first.is("CONSTRAINT") || first.is("PRIMARY") || first.is("UNIQUE") || first.is("CHECK")
                || first.is("FOREIGN")) {
                // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if (first.is("PRIMARY") && definition.size() == 5
                    && std::ranges::find(integer_columns, definition[3].text) != integer_columns.end()) {
                    auto column = std::ranges::find(table.columns, definition[3].text);
                    table.rowid_alias = static_cast<int>(column - table.columns.begin());
                }
                continue;
            }
            table.columns.push_back(first.text);
            table.types.push_back(declared_type(definition));
            bool integer_type = definition.size() > 1 && definition[1].is("INTEGER");
            if (integer_type) {
                integer_columns.push_back(first.text);
            }
            for (std::size_t i = 1; i + 1 < definition.size(); ++i) {
                if (integer_type && definition[i].is("PRIMARY") && definition[i + 1].is("KEY")
                    && !(i + 2 < definition.size() && definition[i + 2].is("DESC"))) {
                    table.rowid_alias = static_cast<int>(table.columns.size()) - 1;
                }
            }
        } while (accept(","));
        return table;
    }

    /** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
    sql::CreateIndex create_index() {
        expect("CREATE");
        accept("UNIQUE");
        expect("INDEX");
        skip_if_not_exists();
        sql::CreateIndex index;
        index.name = qualified_name();
        expect("ON");
        index.table = name();
        expect("(");
        do {
            index.columns.push_back(name());
            if (accept("COLLATE")) {
                name();
            }
            if (!accept("ASC")) {
                accept("DESC");
            }
        } while (accept(","));
        expect(")");
        index.partial = accept("WHERE");
        return index;
    }

    void finish() {
        accept(";");
        if (peek().kind != Kind::end) {
            throw error("unexpected text");
        }
    }

private:
    sql::ExprPtr result_column() {
        if (accept("*")) {
            return make(sql::Star{});
        }
        if (peek().is("COUNT") && tokens_[position_ + 1].is("(")) {
            position_ += 2;
            expect("*");
            expect(")");
            return make(sql::CountStar{});
        }
        sql::ExprPtr column = expression();
        if (accept("AS")) {
            name(); // aliases don't show up in the output, so there's nothing to keep
        }
        return column;
    }

    // Precedence, loosest first: OR, AND, comparisons.

    sql::ExprPtr expression() {
        sql::ExprPtr left = and_expression();
        while (accept("OR")) {
            left = make(sql::Binary{"OR", left, and_expression()});
        }
        return left;
    }

    sql::ExprPtr and_expression() {
        sql::ExprPtr left = comparison();
        while (accept("AND")) {
            left = make(sql::Binary{"AND", left, comparison()});
        }
        return left;
    }

    sql::ExprPtr comparison() {
        sql::ExprPtr left = primary();
        for (std::string_view op : {"=", "==", "!=", "<>", "<=", ">=", "<", ">"}) {
            if (accept(op)) {
                std::string normalized = op == "==" ? "=" : op == "<>" ? "!=" : std::string(op);
                return make(sql::Binary{std::move(normalized), left, primary()});
            }
        }
        return left;
    }

    sql::ExprPtr primary() {
        const Token& token = peek();
        if (accept("(")) {
            sql::ExprPtr inner = expression();
            expect(")");
            return inner;
        }
        if (accept("-")) {
            return make(sql::Literal{negate(number(expect_kind(Kind::number).text))});
        }
        if (token.kind == Kind::string) {
            ++position_;
            return make(sql::Literal{token.text});
        }
        if (token.kind == Kind::number) {
            ++position_;
            return make(sql::Literal{number(token.text)});
        }
        if (accept("NULL")) {
            return make(sql::Literal{std::monostate{}});
        }
        std::string column = name();
        if (accept(".")) {
            column = name(); // table.column: there's only ever one table, so drop its name
        }
        return make(sql::Column{std::move(column)});
    }

    /** The tokens of one column or constraint definition, up to the comma or bracket that ends it. */
    std::vector<Token> definition_tokens() {
        std::vector<Token> definition;
        int depth = 0;
        while (true) {
            const Token& token = peek();
            if (token.kind == Kind::end) {
                throw std::invalid_argument("CREATE TABLE ended early");
            }
            if (depth == 0 && (token.is(",") || token.is(")"))) {
                if (definition.empty()) {
                    throw std::invalid_argument("empty column definition");
                }
                return definition;
            }
            if (token.is("(")) {
                ++depth;
            } else if (token.is(")")) {
                --depth;
            }
            definition.push_back(token);
            ++position_;
        }
    }

    void skip_if_not_exists() {
        if (accept("IF")) {
            expect("NOT");
            expect("EXISTS");
        }
    }

    /** A name, possibly with a schema in front of it, as in main.apples. */
    std::string qualified_name() {
        std::string result = name();
        if (accept(".")) {
            result = name();
        }
        return result;
    }

    const Token& peek() const {
        return tokens_[position_];
    }

    bool accept(std::string_view text) {
        if (peek().is(text)) {
            ++position_;
            return true;
        }
        return false;
    }

    void expect(std::string_view text) {
        if (!accept(text)) {
            throw error("expected " + upper(text));
        }
    }

    const Token& expect_kind(Kind kind) {
        const Token& token = peek();
        if (token.kind != kind) {
            throw error("expected a " + std::string(kind_name(kind)));
        }
        ++position_;
        return token;
    }

    std::string name() {
        const Token& token = peek();
        if (!token.is_name() && token.kind != Kind::string) {
            throw error("expected a name");
        }
        ++position_;
        return token.text;
    }

    std::invalid_argument error(const std::string& message) const {
        const Token& token = peek();
        std::string near = token.kind == Kind::end ? "the end" : "\"" + token.text + "\"";
        return std::invalid_argument(message + " near " + near);
    }

    std::vector<Token> tokens_;
    std::size_t position_ = 0;
};

} // namespace

namespace sql {

bool CreateTable::is_real(std::size_t column) const {
    std::string type = upper(types[column]);
    for (std::string_view other : {"INT", "CHAR", "CLOB", "TEXT", "BLOB"}) {
        if (type.contains(other)) {
            return false;
        }
    }
    return type.contains("REAL") || type.contains("FLOA") || type.contains("DOUB");
}

Select parse_select(std::string_view text) {
    Parser parser(text);
    Select select = parser.select();
    parser.finish();
    return select;
}

CreateTable parse_create_table(std::string_view text) {
    return Parser(text).create_table();
}

CreateIndex parse_create_index(std::string_view text) {
    return Parser(text).create_index();
}

bool same_name(std::string_view a, std::string_view b) {
    return std::ranges::equal(a, b, [](char x, char y) {
        return std::tolower(static_cast<unsigned char>(x)) == std::tolower(static_cast<unsigned char>(y));
    });
}

} // namespace sql
