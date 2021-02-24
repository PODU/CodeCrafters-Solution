#pragma once

// Tree objects: a directory listing of names, modes and the hashes of what they point to.

#include <filesystem>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "index.hpp"
#include "repository.hpp"

namespace git::trees {

inline constexpr std::string_view kDirectory = "40000";
inline constexpr std::string_view kFile = "100644";
inline constexpr std::string_view kExecutable = "100755";
inline constexpr std::string_view kSymlink = "120000";
inline constexpr std::string_view kSubmodule = "160000";

struct Entry {
    std::string mode;
    std::string name;
    std::string hash;  // hex

    bool is_tree() const { return mode == kDirectory; }
};

// Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators.
std::vector<Entry> parse(std::string_view content);

// Snapshots a directory as a tree, writing blobs and subtrees as it goes.
// Returns nothing for a directory with nothing to store: Git can't record empty directories.
std::optional<std::string> write_tree(const Repository& repository, const std::filesystem::path& directory);

// Recreates a tree's files under a directory, and records each one for the index.
void checkout(const Repository& repository, const std::string& tree_hash, const std::filesystem::path& directory,
              const std::string& prefix, std::vector<index::Entry>& checked_out);

}  // namespace git::trees
