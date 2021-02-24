#include "database.hpp"
#include "query.hpp"
#include "sql.hpp"

#include <algorithm>
#include <cstdio>
#include <exception>
#include <iostream>
#include <string>
#include <string_view>
#include <vector>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

namespace {

void dbinfo(Database& database, std::ostream& out) {
    auto schema = database.schema();
    auto tables = std::ranges::count_if(schema, [](const Database::SchemaEntry& entry) { return entry.type == "table"; });
    out << "database page size: " << database.page_size() << '\n';
    out << "number of tables: " << tables << '\n';
}

/** Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables. */
void tables(Database& database, std::ostream& out) {
    std::vector<std::string> names;
    for (const Database::SchemaEntry& entry : database.schema()) {
        if (entry.type == "table" && !entry.name.starts_with("sqlite_")) {
            names.push_back(entry.name);
        }
    }
    std::ranges::sort(names);
    for (std::size_t i = 0; i < names.size(); ++i) {
        out << (i == 0 ? "" : " ") << names[i];
    }
    out << '\n';
}

std::string_view strip(std::string_view text) {
    constexpr std::string_view whitespace = " \t\n\v\f\r";
    auto start = text.find_first_not_of(whitespace);
    if (start == std::string_view::npos) {
        return {};
    }
    return text.substr(start, text.find_last_not_of(whitespace) - start + 1);
}

} // namespace

/** ./your_program.sh <database path> <command> */
int main(int argc, char* argv[]) {
    if (argc < 3) {
        std::cerr << "usage: ./your_program.sh <database path> <command>\n";
        return 1;
    }
#ifdef _WIN32
    // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
    _setmode(_fileno(stdout), _O_BINARY);
#endif

    try {
        Database database(argv[1]);
        std::string_view command = strip(argv[2]);
        if (command == ".dbinfo") {
            dbinfo(database, std::cout);
        } else if (command == ".tables") {
            tables(database, std::cout);
        } else if (command.starts_with(".")) {
            throw QueryError("unknown command: " + std::string(command));
        } else {
            Query(database).run(sql::parse_select(command), std::cout);
        }
        std::cout.flush();
    } catch (const std::exception& e) {
        std::cout.flush();
        std::cerr << "Error: " << e.what() << '\n';
        return 1;
    }
}
