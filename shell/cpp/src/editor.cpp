// The line editor (typing, cursor keys, history, TAB) and the completer behind TAB.

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdlib>
#include <dirent.h>
#include <fcntl.h>
#include <set>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#include "shell.hpp"

namespace {

constexpr std::string_view kCharsToEscape = " \t'\"\\$&|<>;()*?#`!";
constexpr std::string_view kBuiltins[] = {"cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"};

// Which word the cursor is on, read with the same quote and escape rules as the parser.
struct WordUnderCursor {
    std::vector<std::string> earlier;
    std::string text;
    std::size_t start = 0;
    bool after_redirection = false;

    explicit WordUnderCursor(std::string_view before_cursor) {
        char quote = 0;
        auto finish = [&](std::size_t next_start) {
            if (!text.empty()) {
                if (!after_redirection) earlier.push_back(text);
                after_redirection = false;
                text.clear();
            }
            start = next_start;
        };
        for (std::size_t i = 0; i < before_cursor.size(); i++) {
            char c = before_cursor[i];
            bool has_next = i + 1 < before_cursor.size();
            if (quote == '\'') {
                if (c == '\'') quote = 0;
                else text += c;
            } else if (quote == '"') {
                if (c == '"') quote = 0;
                else if (c == '\\' && has_next && std::string_view("\"\\$`").find(before_cursor[i + 1]) != std::string_view::npos) text += before_cursor[++i];
                else text += c;
            } else if (c == '\'' || c == '"') {
                quote = c;
            } else if (c == '\\' && has_next) {
                text += before_cursor[++i];
            } else if (std::isspace(static_cast<unsigned char>(c))) {
                finish(i + 1);
            } else if (c == '|' || c == '&') {
                finish(i + 1);
                earlier.clear();  // a new command starts here
                after_redirection = false;
            } else if (c == '>') {
                finish(i + 1);
                after_redirection = true;
            } else {
                text += c;
            }
        }
    }

    bool in_command_position() const { return earlier.empty() && !after_redirection; }
};

std::string render(const std::string& text, bool escape) {
    if (!escape) return text;
    std::string escaped;
    for (char c : text) {
        if (kCharsToEscape.find(c) != std::string_view::npos) escaped += '\\';
        escaped += c;
    }
    return escaped;
}

// One match is completed in full, several are completed as far as they agree, and
// otherwise the user has a choice to make. candidates maps name to "is a directory".
Completion choose(const WordUnderCursor& word, const std::string& directory_part, const std::map<std::string, bool>& candidates, bool escape) {
    Completion completion{word.start, std::nullopt, {}};
    if (candidates.empty()) return completion;
    if (candidates.size() == 1) {
        const auto& [name, is_dir] = *candidates.begin();
        completion.replacement = render(directory_part + name, escape) + (is_dir ? "/" : " ");
        return completion;
    }
    // In sorted order the first and last names differ the most, so what they share,
    // everything in between shares too.
    const std::string& first = candidates.begin()->first;
    const std::string& last = candidates.rbegin()->first;
    auto mismatch = std::mismatch(first.begin(), first.end(), last.begin(), last.end());
    std::string common(first.begin(), mismatch.first);
    std::string typed = word.text.substr(directory_part.size());
    if (common.size() > typed.size() && common.starts_with(typed)) {
        completion.replacement = render(directory_part + common, escape);
        return completion;
    }
    for (const auto& [name, is_dir] : candidates) completion.choices.push_back(is_dir ? name + "/" : name);
    return completion;
}

void list_directory(const std::string& path, const std::string& prefix, bool executables_only, std::map<std::string, bool>& out) {
    DIR* dir = opendir(path.c_str());
    if (!dir) return;  // PATH often lists directories that don't exist
    while (dirent* entry = readdir(dir)) {
        std::string name = entry->d_name;
        if (name == "." || name == ".." || !name.starts_with(prefix)) continue;
        std::string full = path + "/" + name;
        if (executables_only) {
            if (is_executable_file(full)) out.emplace(name, false);
        } else {
            out.emplace(name, is_directory(full));
        }
    }
    closedir(dir);
}

// bash's calling convention: the command, the word being completed and the word before
// it. For `git <TAB>` the word before it is `git` itself.
std::vector<std::string> run_script(const std::string& script, const WordUnderCursor& word, const std::string& line, std::size_t cursor) {
    std::vector<std::string> lines;
    int fds[2];
    if (pipe(fds) != 0) return lines;
    std::string command = word.earlier.empty() ? "" : word.earlier.front();
    std::string previous = word.earlier.empty() ? "" : word.earlier.back();
    std::string point = std::to_string(cursor);  // the cursor is already a byte offset
    pid_t pid = fork();
    if (pid == 0) {
        setenv("COMP_LINE", line.c_str(), 1);
        setenv("COMP_POINT", point.c_str(), 1);
        int null = open("/dev/null", O_RDWR);
        if (null >= 0) {
            dup2(null, STDIN_FILENO);
            dup2(null, STDERR_FILENO);
            close(null);
        }
        dup2(fds[1], STDOUT_FILENO);
        close(fds[0]);
        close(fds[1]);
        execl(script.c_str(), script.c_str(), command.c_str(), word.text.c_str(), previous.c_str(), static_cast<char*>(nullptr));
        _exit(127);
    }
    close(fds[1]);
    if (pid < 0) {
        close(fds[0]);
        return lines;
    }
    std::string output;
    char buffer[4096];
    while (true) {
        ssize_t n = read(fds[0], buffer, sizeof buffer);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        output.append(buffer, static_cast<std::size_t>(n));
    }
    close(fds[0]);
    while (waitpid(pid, nullptr, 0) < 0 && errno == EINTR) {
    }
    std::string current;
    for (char c : output + "\n") {
        if (c == '\n' || c == '\r') {
            if (current.find_first_not_of(" \t") != std::string::npos) lines.push_back(current);
            current.clear();
        } else {
            current += c;
        }
    }
    return lines;
}

}  // namespace

Completion Shell::complete(const std::string& line, std::size_t cursor) const {
    WordUnderCursor word(std::string_view(line).substr(0, cursor));
    std::map<std::string, bool> candidates;

    if (word.in_command_position() && word.text.find('/') == std::string::npos) {
        if (const char* path = std::getenv("PATH")) {
            std::string dirs = path;
            std::size_t start = 0;
            while (start <= dirs.size()) {
                auto end = dirs.find(':', start);
                if (end == std::string::npos) end = dirs.size();
                if (end > start) list_directory(dirs.substr(start, end - start), word.text, true, candidates);
                start = end + 1;
            }
        }
        for (auto builtin : kBuiltins) {
            if (builtin.starts_with(word.text)) candidates.emplace(builtin, false);
        }
        return choose(word, "", candidates, true);
    }

    if (!word.in_command_position() && !word.after_redirection) {
        if (auto it = completion_scripts.find(word.earlier.front()); it != completion_scripts.end()) {
            for (auto& candidate : run_script(it->second, word, line, cursor)) candidates.emplace(candidate, false);
            // Scripts answer with exact text, so it goes in as is.
            return choose(word, "", candidates, false);
        }
    }

    auto slash = word.text.rfind('/');
    std::string directory_part = slash == std::string::npos ? "" : word.text.substr(0, slash + 1);
    std::string prefix = word.text.substr(directory_part.size());
    auto home = variable("HOME");
    std::string directory = directory_part.starts_with("~/") && home ? *home + "/" + directory_part.substr(2)
                                                                      : resolve(directory_part.empty() ? "." : directory_part);
    list_directory(directory, prefix, false, candidates);
    return choose(word, directory_part, candidates, true);
}

namespace {

constexpr int kCtrlA = 1, kCtrlC = 3, kCtrlD = 4, kCtrlE = 5, kBackspace = 8, kTab = 9;
constexpr int kNewline = 10, kReturn = 13, kCtrlU = 21, kEscape = 27, kDelete = 127;

// One byte straight from the descriptor, or -1 at end of input. Buffering could swallow
// input meant for the program the user is about to run.
int read_byte() {
    unsigned char byte;
    while (true) {
        ssize_t n = read(STDIN_FILENO, &byte, 1);
        if (n == 1) return byte;
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
}

bool is_continuation(char c) { return (static_cast<unsigned char>(c) & 0xC0) == 0x80; }

// The line is kept as UTF-8 bytes; the cursor always sits on a character boundary.
class Editing {
public:
    explicit Editing(std::string prompt) : prompt_(std::move(prompt)) {}

    std::string line;
    std::size_t cursor = 0;

    void insert(const std::string& text) {
        line.insert(cursor, text);
        cursor += text.size();
        write_fd(STDOUT_FILENO, text + line.substr(cursor) + left(columns(cursor, line.size())));
    }

    void delete_before_cursor() {
        if (cursor == 0) return;
        std::size_t start = previous_boundary();
        line.erase(start, cursor - start);
        cursor = start;
        write_fd(STDOUT_FILENO, "\b" + line.substr(cursor) + " " + left(columns(cursor, line.size()) + 1));
    }

    void delete_at_cursor() {
        if (cursor == line.size()) return;
        line.erase(cursor, next_boundary() - cursor);
        write_fd(STDOUT_FILENO, line.substr(cursor) + " " + left(columns(cursor, line.size()) + 1));
    }

    void move_to(std::size_t position) {
        if (position < cursor) {
            write_fd(STDOUT_FILENO, left(columns(position, cursor)));
        } else if (position > cursor) {
            write_fd(STDOUT_FILENO, "\x1b[" + std::to_string(columns(cursor, position)) + "C");
        }
        cursor = position;
    }

    void replace(const std::string& text) {
        line = text;
        cursor = line.size();
        redraw();
    }

    void redraw() const { write_fd(STDOUT_FILENO, "\r\x1b[K" + prompt_ + line + left(columns(cursor, line.size()))); }

    std::size_t previous_boundary() const {
        std::size_t i = cursor;
        while (i > 0 && is_continuation(line[--i])) {
        }
        return i;
    }

    std::size_t next_boundary() const {
        std::size_t i = cursor < line.size() ? cursor + 1 : cursor;
        while (i < line.size() && is_continuation(line[i])) i++;
        return i;
    }

private:
    // Characters (terminal columns, for our purposes) in line[from, to).
    std::size_t columns(std::size_t from, std::size_t to) const {
        return static_cast<std::size_t>(std::count_if(line.begin() + static_cast<long>(from), line.begin() + static_cast<long>(to),
                                                      [](char c) { return !is_continuation(c); }));
    }

    static std::string left(std::size_t n) { return n == 0 ? "" : "\x1b[" + std::to_string(n) + "D"; }

    std::string prompt_;
};

}  // namespace

struct LineEditor::Saved {
    termios settings;
};

LineEditor::LineEditor() {
    original_ = new Saved{};
    have_terminal_ = isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &original_->settings) == 0;
}

LineEditor::~LineEditor() {
    leave_raw_mode();
    delete original_;
}

// Raw mode only matters when stdin is a terminal; otherwise it's left alone.
void LineEditor::enter_raw_mode() {
    if (!have_terminal_) return;
    termios raw = original_->settings;
    // Without ISIG, Ctrl-C reaches us as a plain byte and can clear the line. Output
    // processing stays on, so "\n" still returns to the first column.
    raw.c_lflag &= ~static_cast<tcflag_t>(ICANON | ECHO | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
}

void LineEditor::leave_raw_mode() {
    if (have_terminal_) tcsetattr(STDIN_FILENO, TCSANOW, &original_->settings);
}

std::optional<std::string> LineEditor::read_line(Shell& shell, const std::string& prompt) {
    // Go raw before showing the prompt, so nothing typed straight away gets echoed by
    // the terminal behind our back.
    enter_raw_mode();
    write_fd(STDOUT_FILENO, prompt);

    const auto& entries = shell.history.entries;
    Editing e(prompt);
    std::size_t position = entries.size();
    std::string unfinished;
    bool previous_was_tab = false;
    std::optional<std::string> result;

    while (true) {
        int key = read_byte();
        if (key < 0) {
            if (!e.line.empty()) result = e.line;
            break;
        }
        if (key == kNewline || key == kReturn) {
            write_fd(STDOUT_FILENO, "\n");
            result = e.line;
            break;
        }
        if (key == kCtrlD && e.line.empty()) {
            write_fd(STDOUT_FILENO, "\n");
            break;
        }
        switch (key) {
        case kTab: {
            Completion completion = shell.complete(e.line, e.cursor);
            if (completion.replacement) {
                e.line.replace(completion.word_start, e.cursor - completion.word_start, *completion.replacement);
                e.cursor = completion.word_start + completion.replacement->size();
                e.redraw();
            } else if (previous_was_tab && !completion.choices.empty()) {
                std::string list;
                for (std::size_t i = 0; i < completion.choices.size(); i++) list += (i ? "  " : "") + completion.choices[i];
                write_fd(STDOUT_FILENO, "\n" + list + "\n");
                e.redraw();
            } else {
                write_fd(STDOUT_FILENO, "\a");
            }
            break;
        }
        case kBackspace:
        case kDelete:
            e.delete_before_cursor();
            break;
        case kEscape:
            if (read_byte() != '[') break;
            switch (read_byte()) {
            case 'A':
                if (position > 0) {
                    if (position == entries.size()) unfinished = e.line;
                    e.replace(entries[--position]);
                }
                break;
            case 'B':
                if (position < entries.size()) {
                    position++;
                    e.replace(position == entries.size() ? unfinished : entries[position]);
                }
                break;
            case 'C': e.move_to(e.next_boundary()); break;
            case 'D': e.move_to(e.previous_boundary()); break;
            case 'H': e.move_to(0); break;
            case 'F': e.move_to(e.line.size()); break;
            case '3':
                read_byte();  // the ~ that ends the Delete key's sequence
                e.delete_at_cursor();
                break;
            default: break;
            }
            break;
        case kCtrlA: e.move_to(0); break;
        case kCtrlE: e.move_to(e.line.size()); break;
        case kCtrlU:
            e.line.erase(0, e.cursor);
            e.cursor = 0;
            e.redraw();
            break;
        case kCtrlC:
            write_fd(STDOUT_FILENO, "^C\n" + prompt);
            e.line.clear();
            e.cursor = 0;
            position = entries.size();
            unfinished.clear();
            break;
        case kCtrlD: e.delete_at_cursor(); break;
        default:
            if (key >= 0x20) {
                // Non-ASCII characters arrive as several bytes, and the first says how many.
                std::string character(1, static_cast<char>(key));
                int extra = key >= 0xF0 ? 3 : key >= 0xE0 ? 2 : key >= 0xC0 ? 1 : 0;
                for (int i = 0; i < extra; i++) {
                    int next = read_byte();
                    if (next >= 0) character += static_cast<char>(next);
                }
                e.insert(character);
            }
        }
        previous_was_tab = key == kTab;
    }
    leave_raw_mode();
    return result;
}
