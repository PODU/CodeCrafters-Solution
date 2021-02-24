#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

/**
 * A column value: NULL, an integer, a real, text (always UTF-8 here) or a blob.
 * std::monostate is NULL.
 */
using Value = std::variant<std::monostate, std::int64_t, double, std::string, std::vector<std::uint8_t>>;

/** Comparing and printing column values. */
namespace values {

/**
 * SQLite's sort order: NULL, then numbers, then text, then blobs. Text
 * compares byte by byte as UTF-8, which is the default BINARY collation.
 * Returns a negative number, zero or a positive number, like strcmp.
 */
int compare(const Value& a, const Value& b);

/**
 * Comparison for WHERE. Like SQLite comparing a text column with a number,
 * text that looks like a number is compared as one.
 */
int compare_loosely(const Value& a, const Value& b);

/** Formats a value the way the sqlite3 shell prints it: NULL as nothing at all. */
std::string format(const Value& value);

/** The whole of text as an integer, or nullopt. A leading + or - is allowed. */
std::optional<std::int64_t> parse_integer(std::string_view text);

/** The whole of text as a real, or nullopt. */
std::optional<double> parse_real(std::string_view text);

} // namespace values
