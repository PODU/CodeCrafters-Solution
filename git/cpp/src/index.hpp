#pragma once

// Writes .git/index, the staging area, after a checkout. Without it, real git
// thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).

#include <cstdint>
#include <string>
#include <vector>

#include "repository.hpp"

namespace git::index {

struct Entry {
    std::string path;  // with "/" separators
    std::string mode;  // octal text, as in a tree
    std::string hash;  // hex
    std::uint64_t size;
};

void write(const Repository& repository, std::vector<Entry> entries);

}  // namespace git::index
