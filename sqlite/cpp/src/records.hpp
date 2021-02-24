#pragma once

#include "values.hpp"

#include <cstdint>
#include <span>
#include <vector>

/** How the database stores text. Whatever it is, text comes out as UTF-8. */
enum class TextEncoding { utf8, utf16le, utf16be };

/**
 * The record format, which is how SQLite stores a row: a header listing each
 * column's "serial type", then the column values back to back.
 * https://www.sqlite.org/fileformat.html#record_format
 */
namespace records {

std::vector<Value> decode(std::span<const std::uint8_t> payload, TextEncoding encoding);

} // namespace records
