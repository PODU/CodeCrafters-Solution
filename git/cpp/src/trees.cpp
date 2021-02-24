#include "trees.hpp"

#include <algorithm>
#include <stdexcept>
#include <utility>

namespace fs = std::filesystem;

namespace git::trees {

std::vector<Entry> parse(std::string_view content) {
    std::vector<Entry> entries;
    std::size_t position = 0;
    while (position < content.size()) {
        const auto space = content.find(' ', position);
        const auto nul = content.find('\0', position);
        if (space == std::string_view::npos || nul == std::string_view::npos || nul < space ||
            nul + 21 > content.size()) {
            throw std::runtime_error("tree object is corrupt");
        }
        entries.push_back(Entry{
            std::string(content.substr(position, space - position)),
            std::string(content.substr(space + 1, nul - space - 1)),
            to_hex(content.substr(nul + 1, 20)),
        });
        position = nul + 21;
    }
    return entries;
}

// Only trusts the execute bit where the file system really has one, like git on Windows.
static bool is_executable(const fs::path& file) {
#ifdef _WIN32
    (void)file;
    return false;
#else
    return (fs::status(file).permissions() & fs::perms::owner_exec) != fs::perms::none;
#endif
}

// Git sorts by name, but compares a directory as if its name ended in "/".
// So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
static std::string sort_key(const Entry& entry) {
    return entry.is_tree() ? entry.name + "/" : entry.name;
}

static std::string serialize(std::vector<Entry> entries) {
    std::sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
        // std::string compares chars, which may be signed; git compares unsigned bytes.
        const std::string ka = sort_key(a);
        const std::string kb = sort_key(b);
        return std::lexicographical_compare(ka.begin(), ka.end(), kb.begin(), kb.end(), [](char x, char y) {
            return static_cast<unsigned char>(x) < static_cast<unsigned char>(y);
        });
    });
    std::string out;
    for (const Entry& entry : entries) {
        out += entry.mode;
        out += ' ';
        out += entry.name;
        out += '\0';
        out += from_hex(entry.hash);
    }
    return out;
}

std::optional<std::string> write_tree(const Repository& repository, const fs::path& directory) {
    std::vector<Entry> entries;
    for (const fs::directory_entry& child : fs::directory_iterator(directory)) {
        const std::string name = child.path().filename().string();
        if (name == ".git") {
            continue;
        }
        const fs::file_status status = child.symlink_status();
        if (fs::is_symlink(status)) {
            const std::string target = fs::read_symlink(child.path()).string();
            entries.push_back(Entry{std::string(kSymlink), name, repository.write("blob", target)});
        } else if (fs::is_directory(status)) {
            if (auto subtree = write_tree(repository, child.path())) {
                entries.push_back(Entry{std::string(kDirectory), name, *subtree});
            }
        } else {
            const std::string_view mode = is_executable(child.path()) ? kExecutable : kFile;
            entries.push_back(Entry{std::string(mode), name, repository.write("blob", read_file(child.path()))});
        }
    }
    if (entries.empty()) {
        return std::nullopt;
    }
    return repository.write("tree", serialize(std::move(entries)));
}

void checkout(const Repository& repository, const std::string& tree_hash, const fs::path& directory,
              const std::string& prefix, std::vector<index::Entry>& checked_out) {
    fs::create_directories(directory);
    for (const Entry& entry : parse(repository.read(tree_hash).content)) {
        const fs::path target = directory / entry.name;
        const std::string path = prefix + entry.name;
        if (entry.mode == kDirectory) {
            checkout(repository, entry.hash, target, path + "/", checked_out);
        } else if (entry.mode == kSymlink) {
            const std::string link = repository.read(entry.hash).content;
            fs::create_symlink(fs::path(link), target);
            checked_out.push_back(index::Entry{path, entry.mode, entry.hash, link.size()});
        } else if (entry.mode == kSubmodule) {
            fs::create_directories(target);  // a submodule: just leave an empty directory
            checked_out.push_back(index::Entry{path, entry.mode, entry.hash, 0});
        } else {
            const std::string content = repository.read(entry.hash).content;
            write_file(target, content);
            if (entry.mode == kExecutable) {
                fs::permissions(target, fs::perms::owner_exec | fs::perms::group_exec | fs::perms::others_exec,
                                fs::perm_options::add);
            }
            checked_out.push_back(index::Entry{path, entry.mode, entry.hash, content.size()});
        }
    }
}

}  // namespace git::trees
