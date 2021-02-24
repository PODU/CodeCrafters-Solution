#pragma once

// Commit objects are plain text: headers, a blank line, then the message.

#include <string>
#include <vector>

#include "repository.hpp"

namespace git::commits {

std::string commit(const Repository& repository, const std::string& tree, const std::vector<std::string>& parents,
                   const std::string& message);

// The tree a commit points to, from its first line: "tree <hash>".
std::string tree_of(const Repository& repository, const std::string& commit_hash);

}  // namespace git::commits
