#pragma once

#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <sys/types.h>
#include <vector>

struct Redirection {
    int fd;  // 1 for stdout, 2 for stderr
    std::string target;
    bool append;
};

struct Command {
    std::vector<std::string> argv;
    std::vector<Redirection> redirections;
};

// A whole input line: one command, or several joined by pipes, maybe ending in &.
struct ParsedLine {
    std::vector<Command> commands;
    bool background = false;
};

struct SyntaxError {
    std::string token;
};

class Shell;

bool is_valid_name(std::string_view name);
// Throws SyntaxError.
ParsedLine parse_line(const std::string& line, const Shell& shell);

// Writes everything to fd, retrying on EINTR. Errors such as EPIPE are ignored.
void write_fd(int fd, std::string_view text);
bool is_executable_file(const std::string& path);
bool is_directory(const std::string& path);

// Everything started for one line. Its fate is decided by the last command.
class Pipeline {
public:
    std::vector<pid_t> pids;
    std::vector<bool> reaped;
    pid_t last = 0;  // 0 when the line ran inside the shell

    bool finished();
    void wait();
    void stop_stragglers();

private:
    bool reap_if_done(std::size_t i);
};

struct Job {
    int number;
    Pipeline pipeline;
    std::string command;
};

class History {
public:
    std::vector<std::string> entries;

    std::string format(std::size_t limit) const;
    bool read_from(const std::string& path);
    bool write_to(const std::string& path);
    bool append_unsaved_to(const std::string& path);
    void load_at_startup(const std::string& path);
    void clear();

private:
    std::size_t saved_ = 0;  // entries before this index are already on disk
};

// What TAB should do. If replacement is set it replaces line[word_start, cursor) (byte
// offsets); otherwise choices lists what the user could pick from (empty if nothing matched).
struct Completion {
    std::size_t word_start = 0;
    std::optional<std::string> replacement;
    std::vector<std::string> choices;
};

// The read-eval-print loop, plus the state that builtins are allowed to change.
class Shell {
public:
    std::string cwd;  // logical: the path the user went through, symlinks untouched
    std::map<std::string, std::optional<std::string>> variables;  // nullopt: declared, no value
    std::map<std::string, std::string> completion_scripts;
    History history;
    std::vector<Job> jobs;
    bool exit_requested = false;
    int exit_status = 0;

    Shell();
    int run();

    std::optional<std::string> variable(const std::string& name) const;
    std::string resolve(const std::string& path) const;

    static bool is_builtin(std::string_view name);
    std::optional<std::string> locate(const std::string& name) const;
    void run_builtin(const std::vector<std::string>& argv, int out, int err);
    void report_jobs(int out, bool include_running);

    Completion complete(const std::string& line, std::size_t cursor) const;

private:
    void execute(const std::string& line);
    Pipeline start(const ParsedLine& parsed);
};

class LineEditor {
public:
    LineEditor();
    ~LineEditor();
    // The next line, or nullopt at end of input.
    std::optional<std::string> read_line(Shell& shell, const std::string& prompt);

private:
    void enter_raw_mode();
    void leave_raw_mode();
    bool have_terminal_ = false;
    struct Saved;
    Saved* original_ = nullptr;
};
