#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include <unistd.h>

#include "files.hpp"
#include "regex.hpp"
#include "utf8.hpp"

namespace {

const char* const kHighlightStart = "\033[01;31m";
const char* const kHighlightEnd = "\033[m";
const char* const kUsage = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]";

struct Options {
    bool only_matching = false;
    bool recursive = false;
    std::string color = "never";
};

class Grep {
public:
    Grep(Regex regex, Options options)
        : regex_(std::move(regex)), options_(std::move(options)),
          highlight_(options_.color == "always" || (options_.color == "auto" && isatty(STDOUT_FILENO))) {}

    // grep's exit code: 0 if something matched, 1 if nothing did, 2 on errors.
    int run(const std::vector<std::string>& paths) {
        if (paths.empty() && options_.recursive) {
            walk(".", ""); // paths like grep shows them: fruits.txt, not ./fruits.txt
        } else if (paths.empty()) {
            const std::string content{std::istreambuf_iterator<char>(std::cin), std::istreambuf_iterator<char>()};
            search(content, nullptr);
        } else {
            const bool show_names = paths.size() > 1;
            for (const auto& path : paths) {
                const std::string trimmed = without_trailing_slashes(path);
                if (files::kind_of(trimmed) == files::Kind::Directory) {
                    if (options_.recursive) {
                        walk(trimmed, trimmed.back() == '/' ? trimmed : trimmed + "/");
                    } else {
                        error(path, "Is a directory");
                    }
                } else {
                    search_file(path, path, show_names);
                }
            }
        }

        std::cout.flush();
        if (any_errors_) {
            return 2;
        }
        return any_line_matched_ ? 0 : 1;
    }

private:
    // "dir/" and "dir" both mean dir, and its files show up as dir/name.
    static std::string without_trailing_slashes(std::string path) {
        while (path.size() > 1 && path.back() == '/') {
            path.pop_back();
        }
        return path;
    }

    // Depth first, in name order. With -r, every match gets its file's path in front.
    void walk(const std::string& directory, const std::string& prefix) {
        std::vector<std::string> names;
        std::string message;
        if (!files::list_directory(directory, names, message)) {
            error(directory, message);
            return;
        }
        const std::string separator = directory.back() == '/' ? "" : "/";
        for (const auto& name : names) {
            const std::string path = directory + separator + name;
            switch (files::kind_of(path)) {
            case files::Kind::Directory:
                walk(path, prefix + name + "/");
                break;
            case files::Kind::Regular:
                search_file(path, prefix + name, true);
                break;
            default:
                break;
            }
        }
    }

    void search_file(const std::string& path, const std::string& name, bool show_name) {
        std::ifstream in(path, std::ios::binary);
        if (!in) {
            error(name, std::strerror(errno));
            return;
        }
        const std::string content{std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>()};
        if (in.bad()) {
            error(name, std::strerror(errno));
            return;
        }
        search(content, show_name ? &name : nullptr);
    }

    // Lines split on \n. A newline at the very end finishes the last line rather than starting a new one.
    void search(const std::string& content, const std::string* file_name) {
        std::size_t start = 0;
        std::size_t newline;
        while ((newline = content.find('\n', start)) != std::string::npos) {
            search_line(content.substr(start, newline - start), file_name);
            start = newline + 1;
        }
        // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
        if (start < content.size() || content.empty()) {
            search_line(content.substr(start), file_name);
        }
    }

    void search_line(const std::string& line, const std::string* file_name) {
        const DecodedText decoded = decode_utf8(line.data(), line.size());
        std::size_t start = 0;
        std::size_t end = 0;
        if (!regex_.find(decoded.text, 0, start, end)) {
            return;
        }
        any_line_matched_ = true;

        const std::string prefix = file_name ? *file_name + ":" : "";
        // grep ends lines with \n everywhere, so no std::endl.
        if (options_.only_matching) {
            for (const auto& match : matches_in(decoded)) {
                std::cout << prefix << paint(line.substr(match.first, match.second - match.first)) << '\n';
            }
        } else if (highlight_) {
            std::string result = prefix;
            std::size_t written = 0;
            for (const auto& match : matches_in(decoded)) {
                result += line.substr(written, match.first - written);
                result += paint(line.substr(match.first, match.second - match.first));
                written = match.second;
            }
            std::cout << result << line.substr(written) << '\n';
        } else {
            std::cout << prefix << line << '\n';
        }
    }

    // Every non-overlapping match in the line, left to right, as byte ranges.
    // Empty matches are skipped over, since there's nothing in them to print or colour.
    std::vector<std::pair<std::size_t, std::size_t>> matches_in(const DecodedText& decoded) const {
        std::vector<std::pair<std::size_t, std::size_t>> matches;
        std::size_t from = 0;
        std::size_t start = 0;
        std::size_t end = 0;
        while (from <= decoded.text.size() && regex_.find(decoded.text, from, start, end)) {
            if (end == start) {
                from = start + 1;
            } else {
                matches.emplace_back(decoded.offsets[start], decoded.offsets[end]);
                from = end;
            }
        }
        return matches;
    }

    std::string paint(const std::string& text) const {
        return highlight_ ? kHighlightStart + text + kHighlightEnd : text;
    }

    void error(const std::string& name, const std::string& message) {
        std::cout.flush();
        std::cerr << "grep: " << name << ": " << message << '\n';
        any_errors_ = true;
    }

    Regex regex_;
    Options options_;
    bool highlight_;
    bool any_line_matched_ = false;
    bool any_errors_ = false;
};

[[noreturn]] void usage_error(const std::string& message) {
    if (!message.empty()) {
        std::cerr << "grep: " << message << '\n';
    }
    std::cerr << kUsage << '\n';
    std::exit(2);
}

} // namespace

int main(int argc, char* argv[]) {
    std::ios::sync_with_stdio(false);

    Options options;
    const char* pattern = nullptr;
    std::vector<std::string> paths;
    bool options_over = false;

    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        if (options_over || arg.empty() || arg[0] != '-' || arg == "-") {
            if (pattern == nullptr) {
                pattern = argv[i];
            } else {
                paths.push_back(arg);
            }
        } else if (arg == "--") {
            options_over = true;
        } else if (arg.compare(0, 7, "--color") == 0) {
            const std::string when = arg.compare(0, 8, "--color=") == 0 ? arg.substr(8) : "auto";
            if (when != "always" && when != "never" && when != "auto") {
                usage_error("invalid argument '" + when + "' for '--color'");
            }
            options.color = when;
        } else if (arg == "-e" && i + 1 < argc) {
            pattern = argv[++i];
        } else {
            // Short flags can be bunched together, as in -oE.
            for (std::size_t j = 1; j < arg.size(); ++j) {
                switch (arg[j]) {
                case 'E': break; // extended syntax is the only kind we speak
                case 'o': options.only_matching = true; break;
                case 'r': options.recursive = true; break;
                default: usage_error(std::string("invalid option -- '") + arg[j] + "'");
                }
            }
        }
    }
    if (pattern == nullptr) {
        usage_error("");
    }

    try {
        Grep grep(Regex::compile(decode_utf8(pattern, std::strlen(pattern)).text), options);
        return grep.run(paths);
    } catch (const std::invalid_argument& e) {
        std::cerr << "grep: " << e.what() << '\n';
        return 2;
    }
}
