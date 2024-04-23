#pragma once

#include <filesystem>
#include <string_view>

class Database;

/// Reads RDB snapshots. Only string values are supported, which covers the challenge.
/// The layout is described at https://rdb.fnordig.de/file_format.html
namespace rdb {

/// A missing file just means we start out empty.
void loadFile(const std::filesystem::path& file, Database& db);

void load(std::string_view data, Database& db);

}  // namespace rdb
