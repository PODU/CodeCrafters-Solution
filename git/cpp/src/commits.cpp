#include "commits.hpp"

#include <ctime>
#include <stdexcept>

namespace git::commits {

static constexpr const char* kAuthor = "CodeCrafters C++ <cpp@codecrafters.io>";

// Seconds since the epoch and the local UTC offset, like "1700000000 +0530".
static std::string timestamp() {
    const std::time_t now = std::time(nullptr);
    std::tm local{};
    localtime_r(&now, &local);
    char offset[8];
    std::strftime(offset, sizeof offset, "%z", &local);
    return std::to_string(static_cast<long long>(now)) + " " + offset;
}

std::string commit(const Repository& repository, const std::string& tree, const std::vector<std::string>& parents,
                   const std::string& message) {
    std::string text = "tree " + tree + "\n";
    for (const std::string& parent : parents) {
        text += "parent " + parent + "\n";
    }
    const std::string when = timestamp();
    text += std::string("author ") + kAuthor + " " + when + "\n";
    text += std::string("committer ") + kAuthor + " " + when + "\n";
    text += "\n";
    text += message;
    if (text.back() != '\n') {
        text += "\n";  // git always ends the message with a newline
    }
    return repository.write("commit", text);
}

std::string tree_of(const Repository& repository, const std::string& commit_hash) {
    const GitObject commit = repository.read(commit_hash);
    if (commit.type != "commit") {
        throw std::runtime_error(commit_hash + " is a " + commit.type + ", not a commit");
    }
    const std::string first_line = commit.content.substr(0, commit.content.find('\n'));
    if (first_line.rfind("tree ", 0) != 0) {
        throw std::runtime_error("commit " + commit_hash + " has no tree");
    }
    return first_line.substr(5, 40);
}

}  // namespace git::commits
