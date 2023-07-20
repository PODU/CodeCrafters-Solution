#pragma once

#include <string>
#include <vector>

// The little bit of filesystem access grep needs. It uses std::filesystem when
// the compiler has it, and POSIX dirent/stat otherwise.
namespace files {

enum class Kind { Missing, Directory, Regular, Other };

Kind kind_of(const std::string& path);

// The names in a directory, sorted, without . and ... Returns false and fills
// error if the directory can't be read.
bool list_directory(const std::string& path, std::vector<std::string>& names, std::string& error);

} // namespace files
